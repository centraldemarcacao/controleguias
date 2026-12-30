/* Controle de Guias — "Enviar guias" (remessa), Destinatários e abertura das etiquetas. Usa o núcleo exposto em window.CG (app.js). */
(() => {
  'use strict';
  const { $, $$, esc, rpc, acao, toast, fmtDH, pill, abrirAcao, registrarAba } = window.CG;

  /* ================= etiquetas: abre etiquetas.html e entrega os dados por postMessage (sem guardar nada no navegador) ================= */
  function janelaEtiquetas() {
    const w = window.open('etiquetas.html', '_blank');
    if (!w) return null;
    let pronto = false, dados = null;
    const tentar = () => { if (pronto && dados) { w.postMessage(dados, window.location.origin); window.removeEventListener('message', ouvir); } };
    function ouvir(ev) { if (ev.source === w && ev.origin === window.location.origin && ev.data && ev.data.tipo === 'pronto') { pronto = true; tentar(); } }
    window.addEventListener('message', ouvir);
    return {
      enviar(d) { dados = Object.assign({ tipo: 'etiquetas' }, d); tentar(); },
      fechar() { try { w.close(); } catch (e) { /* já fechada */ } window.removeEventListener('message', ouvir); },
    };
  }
  window.CG.fila = window.CG.fila || [];   // guias a repetir: vão para a lista de "Enviar guias"
  const dataBrAno = (v) => { const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(v || ''); return m ? `${m[3]}/${m[2]}/${m[1]}` : ''; };
  const SITUACAO = { enviada: ['Enviada', 'av'], entregue: ['Entregue', ''], recebida: ['Recebida', 'ok'] };
  const dataBr = (v) => { const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(v || ''); return m ? `${m[3]}/${m[2]}` : ''; };
  const dadosEtiqueta = (destinatario, quando, itens) => ({ destinatario, quando: fmtDH(quando),
    itens: itens.map((i) => ({ paciente: i.paciente, convenio: i.convenio, tipo: i.tipo, medico: i.medico || '', data: dataBr(i.data_atendimento), numero: i.numero })) });

  const papelAtual = () => (window.CG.estado.perfil || {}).papel;
  const podeExcluir = () => papelAtual() === 'central_guias';          // só o Controle de Guias exclui guias
  const podeGerir = () => ['central_guias', 'admin'].includes(papelAtual());   // destinatários e convênios: gerenciar

  /* ================= ABA Enviar guias ================= */
  const envio = (() => {
    let itens = [], destinos = [], convs = [], meds = [], hist = [], ultimoConv = '', ultimoDest = '', ultimoTipo = 'Consulta', ultima = null;
    const raiz = () => $('#aba-enviar');

    function montar() {
      raiz().innerHTML = `<div class="card" id="en-card"><h2 data-ico="encaminhar">Enviar guias</h2>
        <p class="dica">1) Escolha quem vai receber. 2) Adicione os pacientes, um por um, com o convênio de cada um. 3) Clique em <b>Enviar</b>: o e-mail sai na hora, a planilha é preenchida (aba Consultas ou Quimioterapia, conforme o tipo de cada guia). As etiquetas só são impressas se você marcar a opção abaixo, ou depois, pelo botão <b>Imprimir etiquetas</b>.</p>
        <div id="en-sem-dest" class="msg av" hidden>Nenhum destinatário cadastrado. <button class="btn mini sec fixo" type="button" id="en-ir-dest">Cadastrar destinatário</button></div>
        <label>Destinatário (quem recebe as guias)<select id="en-dest"><option value="">Carregando…</option></select></label>
        <p class="dica" id="en-dest-info"></p>
        <form id="en-add" class="linha" autocomplete="off" novalidate>
          <label>Paciente <small>(somente o nome)</small><input id="en-nome" maxlength="120" required autofocus></label>
          <label>Convênio<select id="en-conv" required><option value="">Carregando…</option></select></label>
          <label>Tipo da guia<select id="en-tipo"><option value="Consulta">Consulta</option><option value="Quimioterapia">Quimioterapia</option></select></label>
          <label>Médico(a)<input id="en-med" list="en-meds" maxlength="80" placeholder="Ex.: Dra. Marcele Aurea"></label><datalist id="en-meds"></datalist>
          <label>Data do atendimento<input id="en-data" type="date"></label>
          <button class="btn sec fixo" type="submit" data-ico="mais">Adicionar</button>
        </form>
        <div id="en-lista"></div>
        <p class="msg er" id="en-erro" role="alert" hidden></p>
        <p class="msg" id="en-resultado" role="status" hidden></p>
        <div class="linha" id="en-pos" hidden><button class="btn sec fixo" id="en-imprimir" type="button" data-ico="imprimir">Imprimir etiquetas desta remessa</button></div>
        <label class="marca"><input type="checkbox" id="en-etq"> Imprimir as etiquetas ao enviar</label>
        <div class="linha"><button class="btn fixo" id="en-enviar" type="button" data-ico="encaminhar" disabled>Enviar</button><button class="btn sec fixo" id="en-limpar" type="button" disabled>Limpar lista</button></div></div>
        <div class="card"><h2 data-ico="relogio">Últimas remessas</h2><div id="en-hist"></div></div>`;
      $('#en-ir-dest').onclick = () => window.CG.irPara('destinatarios');
      $('#en-dest').onchange = () => { ultimoDest = $('#en-dest').value; infoDest(); atualizar(); };
      $('#en-conv').onchange = () => { ultimoConv = $('#en-conv').value; };
      $('#en-add').addEventListener('submit', (ev) => { ev.preventDefault(); adicionar(); });
      window.CG.aoSair($('#en-nome')); window.CG.aoSair($('#en-med'));
      $('#en-enviar').onclick = enviar;
      $('#en-tipo').onchange = () => { ultimoTipo = $('#en-tipo').value; };
      $('#en-imprimir').onclick = () => {
        if (!ultima) return;
        const j = janelaEtiquetas(); if (!j) { toast('O navegador bloqueou a janela. Permita pop-ups deste site.', true); return; }
        j.enviar(dadosEtiqueta(ultima.destinatario, ultima.enviado_em, ultima.itens));
      };
      $('#en-limpar').onclick = () => { itens = []; renderLista(); atualizar(); };
      $('#en-lista').onclick = (ev) => {
        const d = ev.target.closest('[data-dup]');
        if (d) { if (itens.length >= 60) { toast('Máximo de 60 pacientes por remessa.', true); return; } itens.splice(Number(d.dataset.dup) + 1, 0, Object.assign({}, itens[Number(d.dataset.dup)])); renderLista(); atualizar(); return; }
        const b = ev.target.closest('[data-rm]'); if (!b) return; itens.splice(Number(b.dataset.rm), 1); renderLista(); atualizar();
      };
      $('#en-hist').onclick = histClique;
    }

    const destAtual = () => destinos.find((d) => String(d.id) === $('#en-dest').value);
    function infoDest() { const d = destAtual(); $('#en-dest-info').textContent = d ? (d.email ? `O e-mail será enviado para ${d.email}.` : 'Este destinatário não tem e-mail: a remessa e a planilha são registradas, mas nenhum e-mail é enviado.') : ''; }

    function adicionar() {
      const er = $('#en-erro'); er.hidden = true;
      const nome = window.CG.titulo($('#en-nome').value), conv = convs.find((c) => String(c.id) === $('#en-conv').value);
      if (nome.length < 2) { er.textContent = 'Informe o nome do paciente.'; er.hidden = false; return; }
      if (!conv) { er.textContent = 'Escolha o convênio deste paciente.'; er.hidden = false; return; }
      if (itens.length >= 60) { er.textContent = 'Máximo de 60 pacientes por remessa.'; er.hidden = false; return; }
      itens.push({ nome, convenio_id: conv.id, convenio_nome: conv.nome, tipo: $('#en-tipo').value, medico: window.CG.titulo($('#en-med').value), data_atendimento: $('#en-data').value });
      $('#en-nome').value = ''; $('#en-nome').focus(); renderLista(); atualizar();
    }

    function renderLista() {
      $('#en-lista').innerHTML = itens.length
        ? `<div class="tabela-wrap"><table><thead><tr><th>#</th><th>Paciente</th><th>Convênio</th><th>Tipo</th><th>Atendimento</th><th></th></tr></thead><tbody>${itens.map((i, n) => `<tr><td>${n + 1}</td><td><b>${esc(i.nome)}</b></td><td>${esc(i.convenio_nome)}</td><td>${esc(i.tipo)}</td><td>${esc([i.medico, dataBr(i.data_atendimento)].filter(Boolean).join(' · ') || '—')}</td>
          <td class="acoes-linha"><button class="btn mini sec" type="button" data-dup="${n}" aria-label="Duplicar ${esc(i.nome)}">Duplicar</button><button class="btn mini sec perigo-txt" type="button" data-rm="${n}" data-ico="lixeira" aria-label="Remover ${esc(i.nome)}">Remover</button></td></tr>`).join('')}</tbody></table></div>`
        : '<div class="vazio"><span data-ico="pessoas"></span><p>Nenhum paciente na lista. Adicione o primeiro acima.</p></div>';
      if (window.aplicarIcones) window.aplicarIcones($('#en-lista'));
    }
    function atualizar() {
      const d = destAtual(), b = $('#en-enviar');
      b.disabled = !d || !itens.length;
      b.textContent = d && itens.length ? `Enviar ${itens.length} guia(s) para ${d.nome}` : 'Enviar';
      if (window.aplicarIcones) window.aplicarIcones(b.parentElement);
      $('#en-limpar').disabled = !itens.length;
    }

    async function enviar() {
      const d = destAtual(); if (!d || !itens.length) return;
      const er = $('#en-erro'), res = $('#en-resultado'), b = $('#en-enviar'); er.hidden = true; res.hidden = true; b.disabled = true;
      $('#en-pos').hidden = true; ultima = null;
      const jan = $('#en-etq').checked ? janelaEtiquetas() : null;   // só se marcado; abre já (dentro do clique), senão o navegador bloqueia a janela
      if ($('#en-etq').checked && !jan) toast('O navegador bloqueou a janela das etiquetas. Permita pop-ups deste site ou use "Imprimir etiquetas" depois do envio.', true);
      try {
        const r = await acao('remessa_enviar', { p_destinatario_id: d.id, p_itens: itens.map((i) => ({ nome: i.nome, convenio_id: i.convenio_id, tipo: i.tipo, medico: i.medico, data_atendimento: i.data_atendimento })), p_pin: null });
        ultima = { destinatario: r.remessa.destinatario, enviado_em: r.remessa.enviado_em, itens: r.itens };
        if (jan) jan.enviar(dadosEtiqueta(ultima.destinatario, ultima.enviado_em, ultima.itens)); else $('#en-pos').hidden = false;
        const n = r.itens.length; itens = []; renderLista(); atualizar();
        res.className = 'msg av'; res.textContent = `${n} guia(s) registrada(s) para ${d.nome}. ${jan ? 'Etiquetas abertas para impressão. ' : ''}Enviando e-mail e planilha…`; res.hidden = false;
        histCarregar();
        const s = await window.CG.sincronizar();
        res.className = 'msg ' + (s.ok ? 'ok' : 'er'); res.textContent = `${n} guia(s) enviada(s) para ${d.nome}. ${s.texto}`;
        toast(s.ok ? `Remessa enviada para ${d.nome}.` : 'Remessa registrada, mas há envio pendente. Veja a mensagem na tela.', !s.ok);
      } catch (e) { if (jan) jan.fechar(); er.textContent = e.message; er.hidden = false; atualizar(); }
    }

    async function histCarregar() {
      const el = $('#en-hist'); if (!el) return;
      try {
        hist = await rpc('remessas_recentes', { p_limite: 10 });
        el.innerHTML = hist.length ? hist.map((r) => `<details class="lote"><summary><b>${esc(r.destinatario)}</b> · ${r.itens.length} guia(s) · ${fmtDH(r.enviado_em)} · por ${esc(r.enviado_por)}</summary>
          <div class="linha"><button class="btn mini sec fixo" type="button" data-reimp="${r.id}" data-ico="imprimir">Reimprimir etiquetas</button></div>
          <div class="tabela-wrap"><table><thead><tr><th>Paciente</th><th>Convênio</th><th>Tipo</th><th>Guia</th>${podeExcluir() ? '<th></th>' : ''}</tr></thead><tbody>${r.itens.map((i) => `<tr><td><b>${esc(i.paciente)}</b></td><td>${esc(i.convenio)}</td><td>${esc(i.tipo || '')}</td><td>${esc(i.numero)}</td>
          ${podeExcluir() ? `<td><button class="btn mini sec perigo-txt" type="button" data-ex="${i.guide_id}" data-rem="${r.id}" data-ico="lixeira" aria-label="Excluir guia ${esc(i.numero)}">Excluir</button></td>` : ''}</tr>`).join('') || '<tr><td colspan="5" class="vazio">Guias desta remessa foram excluídas.</td></tr>'}</tbody></table></div></details>`).join('')
          : '<div class="vazio"><span data-ico="arquivo"></span><p>Nenhuma remessa enviada ainda.</p></div>';
        if (window.aplicarIcones) window.aplicarIcones(el);
      } catch (e) { el.innerHTML = `<p class="msg er">${esc(e.message)}</p>`; }
    }
    function histClique(ev) {
      const re = ev.target.closest('[data-reimp]'), ex = ev.target.closest('[data-ex]');
      if (re) {
        const r = hist.find((x) => x.id === Number(re.dataset.reimp)); if (!r || !r.itens.length) return;
        const jan = janelaEtiquetas(); if (!jan) { toast('O navegador bloqueou a janela. Permita pop-ups deste site.', true); return; }
        jan.enviar(dadosEtiqueta(r.destinatario, r.enviado_em, r.itens));
      }
      if (ex) {
        const r = hist.find((x) => x.id === Number(ex.dataset.rem)), i = r && r.itens.find((x) => x.guide_id === Number(ex.dataset.ex));
        if (i) window.CG.excluirGuia({ guide_id: i.guide_id, numero: i.numero, paciente: i.paciente, convenio: i.convenio }, histCarregar);
      }
    }

    async function carregar() {
      if (!$('#en-add')) montar();
      try {
        [destinos, convs, meds] = await Promise.all([rpc('destinatarios_listar', { p_somente_ativos: true }), window.CG.convenios(true).then((l) => l.filter((c) => c.ativo)), rpc('medicos_listar', { p_somente_ativos: true })]);
      } catch (e) { toast(e.message, true); return; }
      $('#en-meds').innerHTML = meds.map((m) => `<option value="${esc(m.nome)}"></option>`).join('');
      if (window.CG.fila.length) { itens.push(...window.CG.fila.splice(0).slice(0, Math.max(0, 60 - itens.length))); }
      const sd = $('#en-dest');
      sd.innerHTML = '<option value="">Escolha…</option>' + destinos.map((d) => `<option value="${d.id}">${esc(d.nome)}</option>`).join('');
      if (destinos.some((d) => String(d.id) === ultimoDest)) sd.value = ultimoDest; else if (destinos.length === 1) { sd.value = String(destinos[0].id); ultimoDest = sd.value; }
      $('#en-sem-dest').hidden = destinos.length > 0;
      const sc = $('#en-conv');
      sc.innerHTML = '<option value="">Escolha…</option>' + convs.map((c) => `<option value="${c.id}">${esc(c.nome)}</option>`).join('');
      if (convs.some((c) => String(c.id) === ultimoConv)) sc.value = ultimoConv;
      infoDest(); renderLista(); atualizar(); await histCarregar();
    }
    return { carregar };
  })();

  /* ================= ABA Destinatários ================= */
  const destinatarios = (() => {
    const raiz = () => $('#aba-destinatarios');
    async function carregar() {
      const el = raiz();
      if (!el.innerHTML) el.innerHTML = '<div class="card"><div class="esqueleto" aria-busy="true"></div></div>';
      try {
        const l = await rpc('destinatarios_listar', { p_somente_ativos: false });
        el.innerHTML = `<div class="card"><div class="linha"><h2 class="fixo" data-ico="pessoas">Destinatários</h2>${podeGerir() ? '<button class="btn fixo" id="ds-novo" data-ico="mais">Novo destinatário</button>' : ''}</div>
          <p class="dica">Quem recebe as guias que você envia. O e-mail cadastrado aqui recebe, na hora do envio, a lista de pacientes e convênios. Destinatário que já recebeu remessas não pode ser excluído: desative-o.</p>
          ${l.length ? `<div class="tabela-wrap"><table><thead><tr><th>Nome</th><th>E-mail</th><th>Situação</th><th>Remessas</th>${podeGerir() ? '<th></th>' : ''}</tr></thead><tbody>${l.map((d) => `<tr><td><b>${esc(d.nome)}</b></td><td>${esc(d.email || '—')}</td><td>${d.ativo ? pill('ativo', 'ok') : pill('desativado', 'av')}</td><td>${d.remessas}</td>
            ${podeGerir() ? `<td class="acoes-linha"><button class="btn mini sec" data-ed="${d.id}" data-ico="editar">Editar</button><button class="btn mini sec" data-at="${d.id}">${d.ativo ? 'Desativar' : 'Ativar'}</button><button class="btn mini sec perigo-txt" data-ex="${d.id}" data-ico="lixeira">Excluir</button></td>` : ''}</tr>`).join('')}</tbody></table></div>`
            : '<div class="vazio"><span data-ico="pessoas"></span><p>Nenhum destinatário cadastrado. Cadastre o primeiro para poder enviar guias.</p></div>'}</div>`;
        const por = (id) => l.find((d) => d.id === Number(id));
        if ($('#ds-novo')) $('#ds-novo').onclick = () => formulario(null);
        el.onclick = async (ev) => {
          const b = ev.target.closest('button'); if (!b || b.id === 'ds-novo') return;
          try {
            if (b.dataset.ed) formulario(por(b.dataset.ed));
            else if (b.dataset.at) { const d = por(b.dataset.at); await acao('destinatario_salvar', { p_id: d.id, p_nome: d.nome, p_email: d.email || '', p_ativo: !d.ativo }); toast(d.ativo ? 'Destinatário desativado.' : 'Destinatário ativado.'); await carregar(); }
            else if (b.dataset.ex) { const d = por(b.dataset.ex); if (confirm(`Excluir o destinatário "${d.nome}"? Esta ação não pode ser desfeita.`)) { await acao('destinatario_excluir', { p_id: d.id }); toast('Destinatário excluído.'); await carregar(); } }
          } catch (e) { toast(e.message, true); }
        };
      } catch (e) { el.innerHTML = `<div class="card"><p class="msg er">${esc(e.message)}</p></div>`; }
    }
    function formulario(d) {
      abrirAcao({ titulo: d ? 'Editar destinatário' : 'Novo destinatário', resumo: '', pin: null, rotuloOk: 'Salvar',
        campos: [{ id: 'nome', rotulo: 'Nome de quem recebe', tipo: 'texto', nomePessoa: true, obrigatorio: true, valor: d ? d.nome : '' },
          { id: 'email', rotulo: 'E-mail (opcional; recebe a lista de pacientes)', tipo: 'texto', obrigatorio: false, valor: d ? (d.email || '') : '' }],
        enviar: async ({ vals }) => { await acao('destinatario_salvar', { p_id: d ? d.id : null, p_nome: vals.nome, p_email: vals.email, p_ativo: d ? d.ativo : true }); return d ? 'Destinatário atualizado.' : 'Destinatário cadastrado.'; },
        depois: carregar });
    }
    return { carregar };
  })();

  /* ================= ABA Guias enviadas (busca, situação da guia, repetir) ================= */
  const guias = (() => {
    const raiz = () => $('#aba-guias');
    let dados = null, sel = new Set();
    const atualizarSel = () => {
      if (!$('#gv-nsel')) return; $('#gv-nsel').textContent = `${sel.size} selecionada(s)`;
      $$('#gv-lote [data-lote]').forEach((b) => { b.disabled = !sel.size; });
    };
    async function montar() {
      const [convs, dests, meds, linkPl] = await Promise.all([window.CG.convenios(true), rpc('destinatarios_listar', { p_somente_ativos: false }), rpc('medicos_listar', { p_somente_ativos: false }), rpc('planilha_link').catch(() => null)]);
      const abrirPl = typeof linkPl === 'string' && /^https:\/\/[^\s"'<>]+$/.test(linkPl) ? `<a class="btn sec mini fixo" id="gv-planilha" href="${esc(linkPl)}" target="_blank" rel="noopener noreferrer" data-ico="planilha">Abrir planilha</a>` : '';
      const lote = podeExcluir() ? `<div class="linha" id="gv-lote"><span id="gv-nsel" class="fixo">0 selecionada(s)</span>
          <button class="btn mini sec fixo" type="button" data-lote="entregue" disabled>Marcar entregue</button><button class="btn mini sec fixo" type="button" data-lote="recebida" disabled>Marcar recebida</button>
          <button class="btn mini sec fixo" type="button" data-lote="enviada" disabled>Voltar para enviada</button><button class="btn mini sec fixo" type="button" data-lote="repetir" disabled>Repetir em Enviar guias</button></div>` : '';
      raiz().innerHTML = `<div class="card"><h2 data-ico="busca">Guias enviadas</h2>
        <form id="gv-form" class="linha" autocomplete="off">
          <label>Paciente<input id="gv-q" type="search" placeholder="parte do nome" maxlength="120"></label>
          <label>Convênio<select id="gv-conv"><option value="">Todos</option>${convs.map((c) => `<option value="${c.id}">${esc(c.nome)}</option>`).join('')}</select></label>
          <label>Destinatário<select id="gv-dest"><option value="">Todos</option>${dests.map((d) => `<option value="${d.id}">${esc(d.nome)}</option>`).join('')}</select></label>
          <label>Médico(a)<input id="gv-med" list="gv-meds" maxlength="80" placeholder="parte do nome"><datalist id="gv-meds">${meds.map((m) => `<option value="${esc(m.nome)}"></option>`).join('')}</datalist></label>
          <label>Situação<select id="gv-sit"><option value="">Todas</option><option value="enviada">Enviada</option><option value="entregue">Entregue</option><option value="recebida">Recebida</option></select></label>
          <label>Atendimento de<input id="gv-de" type="date"></label><label>até<input id="gv-ate" type="date"></label>
          <button class="btn fixo" type="submit" data-ico="busca">Buscar</button><button class="btn sec fixo" type="button" id="gv-limpar">Limpar</button></form>
        <div class="linha" id="gv-resumo"></div></div>
        <div class="card"><div class="linha"><b id="gv-total" class="fixo"></b>${abrirPl}<button class="btn sec mini fixo" id="gv-xlsx" data-ico="planilha">Exportar XLSX</button><button class="btn sec mini fixo" id="gv-csv" data-ico="baixar">CSV</button></div>${lote}
        <div class="tabela-wrap"><table><thead><tr>${podeExcluir() ? '<th><input type="checkbox" id="gv-todas" aria-label="Selecionar todas"></th>' : ''}<th>Paciente</th><th>Convênio</th><th>Tipo</th><th>Atendimento</th><th>Destinatário</th><th>Enviada em</th><th>Situação</th><th>Guia</th>${podeExcluir() ? '<th></th>' : ''}</tr></thead><tbody id="gv-corpo"></tbody></table></div></div>`;
      $('#gv-form').addEventListener('submit', (ev) => { ev.preventDefault(); buscar(); });
      $('#gv-limpar').onclick = () => { $('#gv-form').reset(); buscar(); };
      $('#gv-resumo').onclick = (ev) => { const b = ev.target.closest('[data-sit]'); if (!b) return; $('#gv-sit').value = b.dataset.sit; buscar(); };
      const exp = (f) => { if (dados) window.CG.baixarTabela('guias-enviadas', ['Paciente', 'Convênio', 'Tipo', 'Médico', 'Atendimento', 'Destinatário', 'Enviada em', 'Enviada por', 'Situação', 'Guia'], dados.itens.map((g) => [g.paciente, g.convenio, g.tipo || '', g.medico || '', dataBrAno(g.data_atendimento), g.destinatario || '', fmtDH(g.enviado_em), g.enviado_por || '', (SITUACAO[g.situacao] || [''])[0], g.numero]), f); };
      $('#gv-xlsx').onclick = () => exp('xlsx'); $('#gv-csv').onclick = () => exp('csv');
      const repetir = (lista) => {
        lista.forEach((g) => window.CG.fila.push({ nome: g.paciente, convenio_id: g.convenio_id, convenio_nome: g.convenio, tipo: g.tipo || 'Consulta', medico: g.medico || '', data_atendimento: '' }));
        toast(`${lista.length} guia(s) adicionada(s) à lista de Enviar guias. Informe a nova data do atendimento.`); window.CG.irPara('enviar');
      };
      const marcar = async (ids, sit) => {
        try { const r = await acao('guia_situacao', { p_guide_ids: ids, p_situacao: sit }); toast(`${r.atualizadas} guia(s) atualizada(s).`); sel = new Set(); await buscar(); } catch (e) { toast(e.message, true); }
      };
      if ($('#gv-lote')) {
        $('#gv-lote').onclick = (ev) => {
          const b = ev.target.closest('[data-lote]'); if (!b || !sel.size) return;
          if (b.dataset.lote === 'repetir') repetir(dados.itens.filter((g) => sel.has(g.id))); else marcar([...sel], b.dataset.lote);
        };
        $('#gv-todas').onchange = (ev) => { sel = ev.target.checked ? new Set(dados.itens.map((g) => g.id)) : new Set(); $$('#gv-corpo [data-sel]').forEach((c) => { c.checked = ev.target.checked; }); atualizarSel(); };
        $('#gv-corpo').addEventListener('change', (ev) => { const c = ev.target.closest('[data-sel]'); if (!c) return; if (c.checked) sel.add(Number(c.dataset.sel)); else sel.delete(Number(c.dataset.sel)); atualizarSel(); });
      }
      $('#gv-corpo').onclick = (ev) => {
        const b = ev.target.closest('button'); if (!b) return;
        const g = dados.itens.find((x) => x.id === Number(b.dataset.id)); if (!g) return;
        if (b.dataset.sit) marcar([g.id], b.dataset.sit);
        else if (b.dataset.rep) repetir([g]);
        else if (b.dataset.ex) window.CG.excluirGuia({ guide_id: g.id, numero: g.numero, paciente: g.paciente, convenio: g.convenio }, buscar);
      };
    }
    async function buscar() {
      try {
        const sit = $('#gv-sit').value;
        dados = await rpc('guias_enviadas', { p_filtros: { q: $('#gv-q').value.trim(), convenio_id: $('#gv-conv').value, destinatario_id: $('#gv-dest').value, medico: $('#gv-med').value.trim(), situacao: sit, atend_de: $('#gv-de').value, atend_ate: $('#gv-ate').value } });
        sel = new Set([...sel].filter((id) => dados.itens.some((g) => g.id === id)));
        const r = dados.resumo || {};
        $('#gv-resumo').innerHTML = ['', 'enviada', 'entregue', 'recebida'].map((k) => `<button class="btn mini ${sit === k ? '' : 'sec'} fixo" type="button" data-sit="${k}">${k ? SITUACAO[k][0] + 's' : 'Todas'}${k ? `: ${r[k] || 0}` : ''}</button>`).join('');
        $('#gv-total').textContent = `${dados.total} guia(s)${dados.total > dados.itens.length ? ` (mostrando ${dados.itens.length})` : ''}`;
        const central = podeExcluir();
        const prox = { enviada: ['entregue', 'Marcar entregue'], entregue: ['recebida', 'Marcar recebida'], recebida: ['enviada', 'Desfazer'] };
        $('#gv-corpo').innerHTML = dados.itens.length ? dados.itens.map((g) => { const s = SITUACAO[g.situacao] || SITUACAO.enviada, p = prox[g.situacao] || prox.enviada; return `<tr>
          ${central ? `<td><input type="checkbox" data-sel="${g.id}" ${sel.has(g.id) ? 'checked' : ''} aria-label="Selecionar ${esc(g.paciente)}"></td>` : ''}
          <td><b>${esc(g.paciente)}</b></td><td>${esc(g.convenio)}</td><td>${esc(g.tipo || '')}</td><td>${esc([g.medico, dataBrAno(g.data_atendimento)].filter(Boolean).join(' · ') || '—')}</td><td>${esc(g.destinatario || '—')}</td><td>${fmtDH(g.enviado_em)}</td>
          <td>${pill(s[0], s[1])}${g.situacao_em ? `<br><small>${fmtDH(g.situacao_em)}</small>` : ''}</td><td>${esc(g.numero)}</td>
          ${central ? `<td class="acoes-quebra"><button class="btn mini sec" type="button" data-id="${g.id}" data-sit="${p[0]}">${p[1]}</button><button class="btn mini sec" type="button" data-id="${g.id}" data-rep="1">Repetir</button><button class="btn mini sec perigo-txt" type="button" data-id="${g.id}" data-ex="1" data-ico="lixeira" aria-label="Excluir guia ${esc(g.numero)}">Excluir</button></td>` : ''}</tr>`; }).join('')
          : `<tr><td colspan="10" class="vazio">Nenhuma guia com esses filtros.</td></tr>`;
        if ($('#gv-todas')) $('#gv-todas').checked = false;
        atualizarSel();
        if (window.aplicarIcones) window.aplicarIcones($('#gv-corpo'));
      } catch (e) { toast(e.message, true); }
    }
    return { async carregar() { try { if (!$('#gv-form')) await montar(); await buscar(); } catch (e) { toast(e.message, true); } } };
  })();

  /* ================= ABA Médicos ================= */
  const medicos = (() => {
    const raiz = () => $('#aba-medicos');
    async function carregar() {
      const el = raiz();
      if (!el.innerHTML) el.innerHTML = '<div class="card"><div class="esqueleto" aria-busy="true"></div></div>';
      try {
        const l = await rpc('medicos_listar', { p_somente_ativos: false });
        el.innerHTML = `<div class="card"><div class="linha"><h2 class="fixo" data-ico="pessoas">Médicos</h2>${podeGerir() ? '<button class="btn fixo" id="md-novo" data-ico="mais">Novo médico</button>' : ''}</div>
          <p class="dica">Lista usada nas sugestões ao enviar guias e nos filtros. Médicos digitados ao enviar uma guia entram aqui automaticamente.</p>
          ${l.length ? `<div class="tabela-wrap"><table><thead><tr><th>Nome</th><th>Situação</th><th>Guias</th>${podeGerir() ? '<th></th>' : ''}</tr></thead><tbody>${l.map((m) => `<tr><td><b>${esc(m.nome)}</b></td><td>${m.ativo ? pill('ativo', 'ok') : pill('desativado', 'av')}</td><td>${m.guias}</td>
            ${podeGerir() ? `<td class="acoes-linha"><button class="btn mini sec" data-ed="${m.id}" data-ico="editar">Editar</button><button class="btn mini sec" data-at="${m.id}">${m.ativo ? 'Desativar' : 'Ativar'}</button><button class="btn mini sec perigo-txt" data-ex="${m.id}" data-ico="lixeira">Excluir</button></td>` : ''}</tr>`).join('')}</tbody></table></div>`
            : '<div class="vazio"><span data-ico="pessoas"></span><p>Nenhum médico cadastrado ainda.</p></div>'}</div>`;
        const por = (id) => l.find((m) => m.id === Number(id));
        if ($('#md-novo')) $('#md-novo').onclick = () => formulario(null);
        el.onclick = async (ev) => {
          const b = ev.target.closest('button'); if (!b || b.id === 'md-novo') return;
          try {
            if (b.dataset.ed) formulario(por(b.dataset.ed));
            else if (b.dataset.at) { const m = por(b.dataset.at); await acao('medico_salvar', { p_id: m.id, p_nome: m.nome, p_ativo: !m.ativo }); toast(m.ativo ? 'Médico desativado.' : 'Médico ativado.'); await carregar(); }
            else if (b.dataset.ex) { const m = por(b.dataset.ex); if (confirm(`Excluir "${m.nome}" da lista? As guias já enviadas não mudam.`)) { await acao('medico_excluir', { p_id: m.id }); toast('Médico excluído.'); await carregar(); } }
          } catch (e) { toast(e.message, true); }
        };
      } catch (e) { el.innerHTML = `<div class="card"><p class="msg er">${esc(e.message)}</p></div>`; }
    }
    function formulario(m) {
      abrirAcao({ titulo: m ? 'Editar médico' : 'Novo médico', resumo: '', pin: null, rotuloOk: 'Salvar',
        campos: [{ id: 'nome', rotulo: 'Nome do médico(a)', tipo: 'texto', nomePessoa: true, obrigatorio: true, valor: m ? m.nome : '' }],
        enviar: async ({ vals }) => { await acao('medico_salvar', { p_id: m ? m.id : null, p_nome: vals.nome, p_ativo: m ? m.ativo : true }); return m ? 'Médico atualizado.' : 'Médico cadastrado.'; },
        depois: carregar });
    }
    return { carregar };
  })();

  registrarAba('enviar', 'Enviar guias', 'encaminhar', ['central_guias'], envio);
  registrarAba('guias', 'Guias enviadas', 'camadas', ['central_guias', 'gestor', 'admin'], guias);
  registrarAba('destinatarios', 'Destinatários', 'pessoas', ['central_guias', 'gestor', 'admin'], destinatarios);
  registrarAba('medicos', 'Médicos', 'pessoas', ['central_guias', 'gestor', 'admin'], medicos);
})();
