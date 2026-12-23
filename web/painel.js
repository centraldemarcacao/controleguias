/* Controle de Guias — abas Auditoria & Fechamento, Gestão, Convênios, Sincronização e Acessos. Usa o núcleo exposto em window.CG (app.js). */
(() => {
  'use strict';
  const { $, $$, esc, rpc, acao, toast, fmtDH, fmtData, fmtH, STATUS, TIPO, ACAO, PAPEL, KIND, SETOR_NOME, pill, abrirAcao, abrirDetalhe, baixarTabela, estado: E, registrarAba } = window.CG;
  const TZ = (window.APP_CONFIG || {}).TIMEZONE || 'America/Fortaleza';
  const hoje = (delta = 0) => new Date(Date.now() + delta * 864e5).toLocaleDateString('sv-SE', { timeZone: TZ });

  /* ================= ABA Auditoria & Fechamento ================= */
  const fechamento = (() => {
    let fila = null;
    const raiz = () => $('#aba-fechamento');
    const MOTIVO = { extraviada: 'Marcada como extraviada', em_transito: 'Em trânsito', sessao_aberta: 'Sessão aberta sem baixa', ciclo_quimio: 'Ciclo na Quimio', fora_da_central: 'Fora da Central', sla_estourado: 'Prazo estourado no Faturamento' };
    async function carregar() {
      const p = E.perfil.papel; const el = raiz();
      let html = '<div class="card" id="fc-fila"></div>';
      if (['central_guias', 'gestor', 'admin'].includes(p)) html += '<div class="card" id="fc-turnos"></div>';
      if (['central_guias', 'gestor', 'admin'].includes(p)) html += `<div class="card"><h2 data-ico="tabela">Relatório de movimentações</h2><form id="fc-rel" class="linha"><label>De<input type="date" name="ini" value="${hoje(-6)}" required></label><label>Até<input type="date" name="fim" value="${hoje()}" required></label>
        <label>Setor<select name="setor"><option value="">Todos</option>${Object.entries(SETOR_NOME).map(([c, n]) => `<option value="${c}">${n}</option>`).join('')}</select></label>
        <button class="btn fixo" data-fmt="xlsx" type="submit" data-ico="planilha">XLSX</button><button class="btn sec fixo" data-fmt="csv" type="submit">CSV</button></form></div>`;
      if (['gestor', 'admin'].includes(p)) html += '<div class="card" id="fc-aud"></div>';
      el.innerHTML = html; await Promise.all([filaCarregar(), p !== 'recepcao' && p !== 'quimio' ? turnos() : null, ['gestor', 'admin'].includes(p) ? auditoria() : null]);
      const rel = $('#fc-rel'); if (rel) {
        let fmt = 'xlsx'; $$('button', rel).forEach((b) => b.addEventListener('click', () => { fmt = b.dataset.fmt; }));
        rel.addEventListener('submit', async (ev) => { ev.preventDefault();
          try { const r = await rpc('relatorio_movimentacoes', { p_ini: rel.ini.value, p_fim: rel.fim.value, p_setor: rel.setor.value || null });
            if (!r.length) { toast('Nenhuma movimentação no período.', true); return; }
            baixarTabela('movimentacoes-guias', ['Quando', 'Guia', 'Paciente', 'Tipo', 'Ação', 'De', 'Para', 'Entregue por', 'Recebido por', 'Registrado por', 'Sessão', 'Confirmação', 'Assinatura', 'Status depois', 'Notas'],
              r.map((m) => [fmtDH(m.quando), m.guia, m.paciente, TIPO[m.tipo] || m.tipo, ACAO[m.acao] || m.acao, m.de || '', m.para || '', m.entregue_por || '', m.recebido_por || '', m.executado_por, m.sessao || '', m.metodo || '', m.assinatura || '', STATUS[m.status_depois] || m.status_depois, m.notas || '']), fmt);
          } catch (e) { toast(e.message, true); } });
      }
    }
    async function filaCarregar() {
      const el = $('#fc-fila');
      try {
        fila = await rpc('conciliacao_fila'); const it = fila.itens;
        el.innerHTML = `<h2 data-ico="verificar">Fechamento de turno — conciliação</h2><p class="dica">Escopo: <b>${esc(fila.escopo === 'todos' ? 'todos os setores' : SETOR_NOME[fila.escopo] || fila.escopo)}</b>. Confira fisicamente cada guia da lista e marque o resultado. Guias não localizadas ficam como EXTRAVIADA (suspeita) e geram alerta.</p>
          ${it.length ? `<div class="linha"><button class="btn sec mini fixo" id="fc-todas" data-ico="ok">Marcar todas como localizadas</button><button class="btn sec mini fixo" id="fc-xlsx" data-ico="planilha">Exportar XLSX</button><button class="btn sec mini fixo" id="fc-csv">CSV</button></div>
          <div class="tabela-wrap"><table><thead><tr><th>Guia</th><th>Motivo</th><th>Com quem / último recebedor</th><th>Parada</th><th>Resultado</th><th>Nota</th></tr></thead><tbody>${it.map((g) => `<tr class="${g.motivo === 'extraviada' ? 'linha-er' : ''}" data-gid="${g.guide_id}">
            <td><b>${esc(g.guide_number)}</b><br><small>${esc(g.patient_name)} · ${esc(TIPO[g.guide_type])}</small></td><td>${esc(MOTIVO[g.motivo] || g.motivo)}</td>
            <td>${esc(g.sector_name)}<br><small>Último recebedor: ${esc(g.ultimo_recebedor || '—')}${g.horas_com_ultimo_recebedor != null ? ' (' + fmtH(g.horas_com_ultimo_recebedor) + ')' : ''}</small></td><td>${fmtH(g.horas_parada)}</td>
            <td><select data-res aria-label="Resultado da guia ${esc(g.guide_number)}"><option value="nao_conferida">Não conferida</option><option value="localizada">Localizada</option><option value="nao_localizada">NÃO localizada</option></select></td><td><input data-nota maxlength="200" aria-label="Nota"></td></tr>`).join('')}</tbody></table></div>`
          : '<p class="msg ok">Nenhuma guia pendente de conciliação neste escopo.</p>'}
          <label>Observação do fechamento (opcional)<input id="fc-obs" maxlength="300"></label><label>PIN<input id="fc-pin" type="password" inputmode="numeric" maxlength="6" autocomplete="off"></label>
          <p class="msg er" id="fc-erro" hidden role="alert"></p><button class="btn" id="fc-fechar" data-ico="cadeado">Fechar turno</button>`;
        const b = $('#fc-todas'); if (b) b.addEventListener('click', () => $$('[data-res]', el).forEach((s) => { s.value = 'localizada'; }));
        const exp = (f) => baixarTabela('conciliacao-turno', ['Guia', 'Paciente', 'Tipo', 'Motivo', 'Setor', 'Responsável atual', 'Último recebedor', 'Recebido em', 'Horas parada'],
          it.map((g) => [g.guide_number, g.patient_name, TIPO[g.guide_type], MOTIVO[g.motivo] || g.motivo, g.sector_name, g.responsavel_atual || '', g.ultimo_recebedor || '', g.recebido_em ? fmtDH(g.recebido_em) : '', Number(g.horas_parada)]), f);
        if ($('#fc-xlsx')) { $('#fc-xlsx').addEventListener('click', () => exp('xlsx')); $('#fc-csv').addEventListener('click', () => exp('csv')); }
        $('#fc-fechar').addEventListener('click', fechar);
      } catch (e) { el.innerHTML = `<p class="msg er">${esc(e.message)}</p>`; }
    }
    async function fechar() {
      const er = $('#fc-erro'); er.hidden = true; const b = $('#fc-fechar'); b.disabled = true;
      const res = $$('#fc-fila tr[data-gid]').map((tr) => ({ guide_id: Number(tr.dataset.gid), resultado: $('[data-res]', tr).value, nota: $('[data-nota]', tr).value.trim() || null }));
      try { const r = await acao('turno_fechar', { p_resultados: res, p_observacao: $('#fc-obs').value.trim() || null, p_pin: $('#fc-pin').value || null });
        toast(`Turno fechado: ${r.localizadas ?? 0} localizada(s), ${r.nao_localizadas ?? 0} não localizada(s), ${r.nao_conferidas ?? 0} não conferida(s).`); await carregar(); }
      catch (e) { er.textContent = e.message; er.hidden = false; } finally { b.disabled = false; }
    }
    async function turnos() {
      const el = $('#fc-turnos'); if (!el) return;
      try { const r = await rpc('turnos_listar', { p_limite: 15 });
        el.innerHTML = `<h2 data-ico="relogio">Últimos fechamentos</h2>${r.length ? `<div class="tabela-wrap"><table><thead><tr><th>Quando</th><th>Quem fechou</th><th>Escopo</th><th>Fila</th><th>Localizadas</th><th>Não localizadas</th><th>Não conferidas</th><th>Obs.</th></tr></thead><tbody>${r.map((t) => `<tr class="${t.nao_localizadas ? 'linha-er' : ''}"><td>${fmtDH(t.fechado_em)}</td><td>${esc(t.fechado_por)}</td><td>${esc(t.escopo)}</td><td>${t.total_fila}</td><td>${t.localizadas}</td><td>${t.nao_localizadas}</td><td>${t.nao_conferidas}</td><td>${esc(t.observacao || '')}</td></tr>`).join('')}</tbody></table></div>` : '<p class="vazio">Nenhum fechamento registrado ainda.</p>'}`;
      } catch (e) { el.innerHTML = `<p class="msg er">${esc(e.message)}</p>`; }
    }
    async function auditoria() {
      const el = $('#fc-aud'); if (!el) return;
      try { const [r, v] = await Promise.all([rpc('painel_auditoria', { p_limite: 100 }), rpc('auditoria_verificar').catch(() => null)]);
        el.innerHTML = `<h2 data-ico="escudo">Trilha de auditoria global (últimos 100 eventos)</h2>${v ? `<p class="msg ${v.ok === false || v.integra === false ? 'er' : 'ok'}">${v.ok === false || v.integra === false ? 'ALERTA: a cadeia de auditoria não confere.' : 'Cadeia de auditoria íntegra.'}</p>` : ''}
          <div class="tabela-wrap"><table><thead><tr><th>Quando</th><th>Usuário</th><th>Ação</th><th>Guia</th></tr></thead><tbody>${r.map((a) => `<tr${a.guide_id ? ` class="clic" data-id="${a.guide_id}"` : ''}><td>${fmtDH(a.ocorrido_em)}</td><td>${esc(a.usuario_nome)}</td><td>${esc(a.acao)}</td><td>${a.guide_id || ''}</td></tr>`).join('')}</tbody></table></div>`;
        el.onclick = (ev) => { const tr = ev.target.closest('tr[data-id]'); if (tr) abrirDetalhe(Number(tr.dataset.id)); };
      } catch (e) { el.innerHTML = `<p class="msg er">${esc(e.message)}</p>`; }
    }
    return { carregar };
  })();

  /* ================= ABA Gestão ================= */
  const gestao = (() => {
    const raiz = () => $('#aba-gestao');
    const tabela = (cols, linhas) => `<div class="tabela-wrap"><table><thead><tr>${cols.map((c) => `<th>${esc(c)}</th>`).join('')}</tr></thead><tbody>${linhas.length ? linhas.map((l) => `<tr>${l.map((c) => `<td>${c}</td>`).join('')}</tr>`).join('') : `<tr><td colspan="${cols.length}" class="vazio">Sem dados no período.</td></tr>`}</tbody></table></div>`;
    async function carregar() {
      const admin = E.perfil.papel === 'admin';
      raiz().innerHTML = `<div class="card"><form id="gs-per" class="linha"><label>De<input type="date" name="ini" value="${hoje(-29)}"></label><label>Até<input type="date" name="fim" value="${hoje()}"></label><button class="btn fixo" type="submit" data-ico="filtro">Atualizar</button></form></div>
        <div id="gs-corpo"></div><div class="card" id="gs-usuarios"></div>${admin ? '<div class="card" id="gs-param"></div>' : ''}`;
      $('#gs-per').addEventListener('submit', (ev) => { ev.preventDefault(); indicadores(); });
      await Promise.all([indicadores(), usuarios(), admin ? parametros() : null]);
    }
    async function indicadores() {
      const f = $('#gs-per'); const ini = f.ini.value, fim = f.fim.value;
      try {
        const [pr, tc, gg, cp] = await Promise.all([rpc('painel_produtividade', { p_ini: ini, p_fim: fim }), rpc('painel_tempo_custodia', { p_ini: ini, p_fim: fim }), rpc('painel_gargalos', { p_dias: 30 }), rpc('painel_custodia_por_pessoa')]);
        $('#gs-corpo').innerHTML = `<div class="grade g2">
          <div class="card"><h2 data-ico="grafico">Produtividade por setor</h2>${tabela(['Setor', 'Total', 'Despachos', 'Recebimentos', 'Sessões'], pr.por_setor.map((s) => [esc(s.setor), s.total, s.despachos, s.recebimentos, s.sessoes]))}</div>
          <div class="card"><h2 data-ico="grafico">Tempo médio de custódia (horas)</h2>${tabela(['Setor', 'Média', 'Mediana', 'P90', 'Máx.', 'N'], tc.custodia.map((s) => [esc(s.setor), s.media_horas, s.mediana_horas, s.p90_horas, s.max_horas, s.segmentos]))}</div></div>
        <div class="card"><h2 data-ico="pessoas">Produtividade por usuário</h2>${tabela(['Usuário', 'Setor', 'Total', 'Cadastros', 'Despachos', 'Recebimentos', 'Sessões', 'Extravios'], pr.por_usuario.map((u) => [esc(u.usuario), esc(u.setor), u.total, u.criadas, u.despachos, u.recebimentos, u.sessoes, u.extravios]))}
          <div class="linha"><button class="btn sec mini fixo" id="gs-xlsx" data-ico="planilha">Exportar XLSX</button></div></div>
        <div class="grade g2"><div class="card"><h2 data-ico="alerta">Principais gargalos agora</h2>${tabela(['Setor', 'Guias', 'Atrasadas', 'Mais antiga'], gg.agora.map((s) => [esc(s.nome), s.guias_agora, s.sla_estourado ? pill(s.sla_estourado, 'er') : 0, fmtH(s.mais_antiga_horas)]))}
          <h3>Guias paradas há mais tempo</h3>${tabela(['Guia', 'Com', 'Parada'], gg.top_guias_paradas.map((g) => [esc(g.guide_number), esc(g.sector_code) + '<br><small>' + esc(g.current_holder_name || '') + '</small>', fmtH(g.horas_parada)]))}</div>
        <div class="card"><h2 data-ico="camadas">Quem está com quantas guias</h2>${tabela(['Responsável', 'Setor', 'Guias', 'Mais antiga'], cp.map((c) => [esc(c.responsavel || '—'), esc(c.setor), c.guias, fmtH(c.mais_antiga_horas)]))}
          <h3>Alertas do período por tipo</h3>${tabela(['Setor', 'Alerta', 'Qtde'], gg.alertas_periodo.map((a) => [esc(a.setor), esc(KIND[a.kind] || a.kind), a.n]))}
          <h3>Trânsito entre setores (horas)</h3>${tabela(['De', 'Para', 'N', 'Média'], tc.transito.map((t) => [esc(t.de), esc(t.para), t.n, t.media_horas]))}</div></div>`;
        $('#gs-xlsx').addEventListener('click', () => baixarTabela('produtividade', ['Usuário', 'Setor', 'Total', 'Cadastros', 'Despachos', 'Recebimentos', 'Sessões', 'Extravios'], pr.por_usuario.map((u) => [u.usuario, u.setor, u.total, u.criadas, u.despachos, u.recebimentos, u.sessoes, u.extravios]), 'xlsx'));
      } catch (e) { $('#gs-corpo').innerHTML = `<p class="msg er">${esc(e.message)}</p>`; }
    }
    async function usuarios() {
      const el = $('#gs-usuarios');
      try { const r = await rpc('painel_usuarios');
        el.innerHTML = `<h2 data-ico="usuario">Usuários</h2>${tabela(['Nome', 'Perfil', 'Setor', 'Situação', ''], r.map((u) => [`${esc(u.nome)}<br><small>${esc(u.email)}</small>`, esc(PAPEL[u.papel]), esc(u.setor || '—'), (u.ativo ? pill('ativo', 'ok') : pill('inativo', 'er')) + (u.bloqueado ? ' ' + pill('PIN bloqueado', 'av') : '') + (u.pin_definido ? '' : ' ' + pill('sem PIN', 'av')),
          `<button class="btn mini sec" data-pin="${u.user_id}" data-n="${esc(u.nome)}">Definir PIN</button> <button class="btn mini sec" data-ativo="${u.user_id}" data-v="${u.ativo ? 0 : 1}">${u.ativo ? 'Desativar' : 'Reativar'}</button>`]))}
          <p class="dica">Novos usuários são cadastrados pelo administrador no SQL Editor (função admin_cadastrar_perfil). O PIN definido aqui precisa ser trocado pelo usuário no primeiro acesso.</p>`;
        el.onclick = (ev) => {
          const p = ev.target.closest('[data-pin]'), a = ev.target.closest('[data-ativo]');
          if (p) { abrirAcao({ titulo: 'Definir PIN provisório', resumo: esc(p.dataset.n), rotuloOk: 'Salvar', campos: [{ id: 'pin', rotulo: 'PIN provisório (4 a 6 dígitos)', tipo: 'texto', obrigatorio: true }],
            enviar: async ({ vals }) => { await acao('painel_definir_pin', { p_user: p.dataset.pin, p_pin: vals.pin }); return 'PIN definido. O usuário trocará no próximo acesso.'; } }); const i = $('#ac-pin'); i.type = 'password'; i.inputMode = 'numeric'; i.maxLength = 6; }
          if (a) { abrirAcao({ titulo: a.dataset.v === '1' ? 'Reativar usuário' : 'Desativar usuário', rotuloOk: 'Confirmar', resumo: 'O histórico do usuário é preservado.', campos: [],
            enviar: async () => { await acao('painel_ativar_usuario', { p_user: a.dataset.ativo, p_ativo: a.dataset.v === '1' }); return 'Situação atualizada.'; }, depois: usuarios }); }
        };
      } catch (e) { el.innerHTML = `<p class="msg er">${esc(e.message)}</p>`; }
    }
    async function parametros() {
      const el = $('#gs-param');
      try { const r = await rpc('painel_parametros');
        el.innerHTML = `<h2 data-ico="sliders">Parâmetros e prazos (SLA)</h2><div class="grade g2"><div>${tabela(['Parâmetro', 'Valor', ''], r.parametros.map((p) => [`<b>${esc(p.chave)}</b><br><small>${esc(p.descricao || '')}</small>`, `<span class="mono">${esc(p.valor)}</span>`, `<button class="btn mini sec" data-chave="${esc(p.chave)}" data-valor="${esc(p.valor)}">Alterar</button>`]))}</div>
          <div>${tabela(['Setor', 'SLA (h)', ''], r.setores.map((s) => [esc(s.name), s.sla_hours, `<button class="btn mini sec" data-sla="${esc(s.code)}" data-h="${s.sla_hours}">Alterar</button>`]))}</div></div>`;
        el.onclick = (ev) => {
          const c = ev.target.closest('[data-chave]'), s = ev.target.closest('[data-sla]');
          if (c) abrirAcao({ titulo: 'Alterar parâmetro', resumo: `<b>${esc(c.dataset.chave)}</b>`, rotuloOk: 'Salvar', campos: [{ id: 'v', rotulo: 'Novo valor', tipo: 'texto', obrigatorio: true, valor: c.dataset.valor }],
            enviar: async ({ vals }) => { await acao('painel_salvar_parametro', { p_chave: c.dataset.chave, p_valor: vals.v }); return 'Parâmetro salvo.'; }, depois: parametros });
          if (s) abrirAcao({ titulo: 'Alterar prazo do setor', resumo: `<b>${esc(SETOR_NOME[s.dataset.sla] || s.dataset.sla)}</b>`, rotuloOk: 'Salvar', campos: [{ id: 'h', rotulo: 'Horas (0,5 a 720)', tipo: 'texto', obrigatorio: true, valor: s.dataset.h }],
            enviar: async ({ vals }) => { await acao('painel_salvar_sla', { p_setor: s.dataset.sla, p_horas: Number(String(vals.h).replace(',', '.')) }); return 'Prazo salvo.'; }, depois: parametros });
        };
      } catch (e) { el.innerHTML = `<p class="msg er">${esc(e.message)}</p>`; }
    }
    return { carregar };
  })();

  /* ================= ABA Convênios ================= */
  const convenios = (() => {
    const raiz = () => $('#aba-convenios');
    const pode = () => ['central_guias', 'gestor', 'admin'].includes(E.perfil.papel);
    async function carregar() {
      const el = raiz();
      if (!el.innerHTML) el.innerHTML = '<div class="card"><div class="esqueleto" aria-busy="true"></div></div>';
      try {
        const l = await window.CG.convenios(true);
        el.innerHTML = `<div class="card"><div class="linha"><h2 class="fixo" data-ico="tabela">Convênios</h2>${pode() ? '<button class="btn fixo" id="cv-novo" data-ico="mais">Novo convênio</button>' : ''}</div>
          <p class="dica">Os convênios ativos aparecem no cadastro da guia e nos filtros. Convênio com guias vinculadas não pode ser excluído: desative-o.</p>
          ${l.length ? `<div class="tabela-wrap"><table><thead><tr><th>Convênio</th><th>Situação</th><th>Guias</th><th></th></tr></thead><tbody>${l.map((c) => `<tr><td><b>${esc(c.nome)}</b></td><td>${c.ativo ? pill('ativo', 'ok') : pill('desativado', 'av')}</td><td>${c.em_uso}</td>
            <td class="acoes-linha">${pode() ? `<button class="btn mini sec" data-ed="${c.id}" data-ico="editar">Editar</button><button class="btn mini sec" data-at="${c.id}">${c.ativo ? 'Desativar' : 'Ativar'}</button><button class="btn mini sec perigo-txt" data-ex="${c.id}" data-ico="lixeira">Excluir</button>` : ''}</td></tr>`).join('')}</tbody></table></div>`
            : '<div class="vazio"><span data-ico="tabela"></span><p>Nenhum convênio cadastrado.</p></div>'}</div>`;
        const por = (id) => l.find((c) => c.id === Number(id));
        const nov = $('#cv-novo'); if (nov) nov.onclick = () => formulario(null);
        el.onclick = async (ev) => {
          const b = ev.target.closest('button'); if (!b) return;
          try {
            if (b.dataset.ed) formulario(por(b.dataset.ed));
            else if (b.dataset.at) { const c = por(b.dataset.at); await acao('convenio_salvar', { p_id: c.id, p_nome: c.nome, p_ativo: !c.ativo }); toast(c.ativo ? 'Convênio desativado.' : 'Convênio ativado.'); await carregar(); }
            else if (b.dataset.ex) { const c = por(b.dataset.ex); if (confirm(`Excluir o convênio "${c.nome}"? Esta ação não pode ser desfeita.`)) { await acao('convenio_excluir', { p_id: c.id }); toast('Convênio excluído.'); await carregar(); } }
          } catch (e) { toast(e.message, true); }
        };
      } catch (e) { el.innerHTML = `<div class="card"><p class="msg er">${esc(e.message)}</p></div>`; }
    }
    function formulario(c) {
      abrirAcao({ titulo: c ? 'Editar convênio' : 'Novo convênio', resumo: '', pin: null, rotuloOk: 'Salvar',
        campos: [{ id: 'nome', rotulo: 'Nome do convênio', tipo: 'texto', obrigatorio: true, valor: c ? c.nome : '' }],
        enviar: async ({ vals }) => { await acao('convenio_salvar', { p_id: c ? c.id : null, p_nome: vals.nome, p_ativo: c ? c.ativo : true }); return c ? 'Convênio atualizado.' : 'Convênio criado.'; },
        depois: carregar });
    }
    return { carregar };
  })();

  /* ================= ABA Sincronização (planilha Google, e-mail e lotes do Forms) ================= */
  const TIPO_SYNC = { planilha_criar: 'Planilha — incluir guia', planilha_excluir: 'Planilha — remover guia', email_criar: 'E-mail ao setor', email_remessa: 'E-mail ao destinatário' };
  const ST_SYNC = { pendente: ['aguardando', 'av'], enviando: ['enviando', 'av'], enviado: ['enviado', 'ok'], erro: ['erro', 'er'], cancelado: ['cancelado', ''] };
  const sync = (() => {
    const raiz = () => $('#aba-sync');
    async function carregar() {
      const el = raiz();
      if (!el.innerHTML) el.innerHTML = '<div class="card"><div class="esqueleto" aria-busy="true"></div></div>';
      try {
        const [st, rl] = await Promise.all([rpc('sync_status', { p_limite: 40 }), rpc('lotes_listar', { p_limite: 20 }).catch(() => [])]);
        const ls = Array.isArray(rl) ? rl : (rl && rl.lotes) || [];
        el.innerHTML = `<div class="card"><div class="linha"><h2 class="fixo" data-ico="nuvem">Sincronização com a planilha e o e-mail</h2>
          <button class="btn fixo" id="sy-agora" data-ico="gerar">Sincronizar agora</button>${st.com_erro ? '<button class="btn sec fixo" id="sy-reproc" data-ico="gerar">Reprocessar os com erro</button>' : ''}</div>
          <p class="msg ${st.com_erro ? 'er' : st.pendentes ? 'av' : 'ok'}">${st.com_erro ? `<b>${st.com_erro}</b> envio(s) com erro.` : st.pendentes ? `<b>${st.pendentes}</b> envio(s) aguardando.` : 'Tudo sincronizado.'}</p>
          ${st.itens.length ? `<div class="tabela-wrap"><table><thead><tr><th>Quando</th><th>Guia</th><th>O que</th><th>Situação</th><th></th></tr></thead><tbody>${st.itens.map((i) => { const [t, c] = ST_SYNC[i.status];
            return `<tr class="${i.status === 'erro' ? 'linha-er' : ''}"><td>${fmtDH(i.atualizado_em)}</td><td>${i.remessa_id ? `Remessa ${i.remessa_id}<br><small>${esc(i.destinatario || '')}</small>` : esc(i.guide_number || '(excluída)')}</td><td>${esc(TIPO_SYNC[i.tipo])}</td><td>${pill(t, c)}${i.erro ? `<br><small>${esc(i.erro)}</small>` : ''}</td>
            <td>${i.status === 'erro' ? `<button class="btn mini sec" data-rp="${i.id}">Reprocessar</button>` : ''}</td></tr>`; }).join('')}</tbody></table></div>` : '<div class="vazio"><span data-ico="nuvem"></span><p>Nenhum envio ainda. Envie guias para ver a sincronização aqui.</p></div>'}</div>
          <div class="card"><h2 data-ico="upload">Lotes recebidos pelo Google Forms</h2><p class="dica">Registro de entrega a destinatário externo. Não altera a custódia das guias.</p>
          ${ls.length ? ls.map((l) => `<details class="lote"><summary><b>${esc(l.destinatario)}</b> · ${esc(l.tipo)} · ${(l.itens || []).length}/${l.total} · ${fmtDH(l.criado_em)}${l.rejeitados ? ` · ${l.rejeitados} recusado(s)` : ''}</summary>
            <div class="tabela-wrap"><table><thead><tr><th>#</th><th>Paciente</th><th>Guia</th></tr></thead><tbody>${(l.itens || []).map((i) => `<tr><td>${i.posicao}</td><td>${esc(i.paciente)}</td><td>${i.guia ? `<b>${esc(i.guia.guide_number)}</b> · ${esc(i.guia.sector_name || '')}` : '<span class="pill">sem guia</span>'}</td></tr>`).join('')}</tbody></table></div></details>`).join('') : '<div class="vazio"><span data-ico="upload"></span><p>Nenhum lote recebido.</p></div>'}</div>`;
        const rodar = async (b, f) => { b.disabled = true; try { await f(); } catch (e) { toast(e.message, true); } await carregar(); };
        $('#sy-agora').onclick = (ev) => rodar(ev.currentTarget, async () => { const r = await window.CG.sincronizar(); toast(r.texto, !r.ok); });
        const rp = $('#sy-reproc'); if (rp) rp.onclick = (ev) => rodar(ev.currentTarget, async () => { await acao('sync_reprocessar', {}); const r = await window.CG.sincronizar(); toast(r.texto, !r.ok); });
        el.onclick = (ev) => { const b = ev.target.closest('[data-rp]'); if (b) rodar(b, async () => { await acao('sync_reprocessar', { p_id: Number(b.dataset.rp) }); const r = await window.CG.sincronizar(); toast(r.texto, !r.ok); }); };
      } catch (e) { el.innerHTML = `<div class="card"><p class="msg er">${esc(e.message)}</p></div>`; }
    }
    return { carregar };
  })();

  /* ================= ABA Acessos (somente o proprietário) ================= */
  const acessos = (() => {
    const raiz = () => $('#aba-acessos');
    const PAPEIS = [['central_guias', 'Central de Guias'], ['recepcao', 'Recepção'], ['quimio', 'Quimioterapia'], ['gestor', 'Gestor (leitura e gestão)'], ['admin', 'Administrador (leitura)']];
    const SETOR_PADRAO = { central_guias: 'CENTRAL', recepcao: 'RECEPCAO', quimio: 'QUIMIO', gestor: 'CENTRAL', admin: 'CENTRAL' };
    async function carregar() {
      const el = raiz();
      if (!el.innerHTML) el.innerHTML = '<div class="card"><div class="esqueleto" aria-busy="true"></div></div>';
      try {
        const l = await rpc('acessos_listar');
        el.innerHTML = `<div class="card"><div class="linha"><h2 class="fixo" data-ico="usuariomais">Acessos ao sistema</h2><button class="btn fixo" id="ac-novo" data-ico="mais">Liberar novo acesso</button></div>
          <p class="dica">Só você (proprietário) vê esta tela. Para liberar: 1) envie o convite por e-mail; 2) a pessoa define a senha pelo link; 3) preencha o perfil e o PIN dela aqui. Sem perfil, o login não enxerga nada.</p>
          <div class="tabela-wrap"><table><thead><tr><th>Nome</th><th>E-mail</th><th>Papel</th><th>Setor</th><th>Situação</th><th></th></tr></thead><tbody>${l.map((p) => `<tr><td><b>${esc(p.nome)}</b></td><td>${esc(p.email)}</td><td>${esc(PAPEL[p.papel] || p.papel)}</td><td>${esc(SETOR_NOME[p.setor] || p.setor || '—')}</td>
            <td>${p.ativo ? pill('ativo', 'ok') : pill('desativado', 'av')}</td><td>${String(p.email).toLowerCase() === String(E.perfil.email || '').toLowerCase() ? '<small>você</small>' : `<button class="btn mini sec" data-at="${esc(p.email)}" data-v="${p.ativo ? 0 : 1}">${p.ativo ? 'Desativar' : 'Reativar'}</button>`}</td></tr>`).join('')}</tbody></table></div></div>`;
        $('#ac-novo').onclick = formulario;
        el.onclick = async (ev) => { const b = ev.target.closest('[data-at]'); if (!b) return;
          if (b.dataset.v === '0' && !confirm(`Desativar o acesso de ${b.dataset.at}?`)) return;
          try { await acao('acesso_ativar', { p_email: b.dataset.at, p_ativo: b.dataset.v === '1' }); toast('Acesso atualizado.'); await carregar(); } catch (e) { toast(e.message, true); } };
      } catch (e) { el.innerHTML = `<div class="card"><p class="msg er">${esc(e.message)}</p></div>`; }
    }
    function formulario() {
      abrirAcao({ titulo: 'Liberar novo acesso', resumo: 'Se a pessoa ainda não tem login, marque "Enviar convite". Se já recebeu o convite e definiu a senha, deixe desmarcado e só preencha o perfil.', pin: null, rotuloOk: 'Salvar',
        campos: [{ id: 'email', rotulo: 'E-mail', tipo: 'texto', obrigatorio: true }, { id: 'nome', rotulo: 'Nome', tipo: 'texto', obrigatorio: true },
          { id: 'papel', rotulo: 'Papel', tipo: 'select', opcoes: PAPEIS, obrigatorio: true },
          { id: 'convite', rotulo: 'Enviar convite por e-mail agora?', tipo: 'select', opcoes: [['sim', 'Sim, enviar convite'], ['nao', 'Não, a pessoa já tem login']], obrigatorio: true },
          { id: 'pin', rotulo: 'PIN inicial (4 a 6 dígitos; a pessoa troca depois)', tipo: 'texto', obrigatorio: true }],
        enviar: async ({ vals }) => {
          const email = vals.email.toLowerCase();
          if (vals.convite === 'sim') await window.CG.fn('guia-sync', { acao: 'convidar', email });
          try { await acao('acesso_salvar', { p_email: email, p_nome: vals.nome, p_papel: vals.papel, p_setor: SETOR_PADRAO[vals.papel], p_pin: vals.pin }); }
          catch (e) { if (vals.convite === 'sim') return 'Convite enviado. Quando a pessoa definir a senha, volte aqui e salve o perfil (convite = "Não").'; throw e; }
          return vals.convite === 'sim' ? 'Convite enviado e perfil cadastrado.' : 'Perfil cadastrado.';
        }, depois: carregar });
    }
    return { carregar };
  })();

  registrarAba('fechamento', 'Auditoria & Fechamento', 'escudo', window.CG.TODOS, fechamento);
  registrarAba('convenios', 'Convênios', 'tabela', window.CG.TODOS, convenios);
  registrarAba('sync', 'Sincronização', 'nuvem', ['central_guias', 'gestor', 'admin'], sync);
  registrarAba('acessos', 'Acessos', 'usuariomais', window.CG.TODOS, acessos);
  registrarAba('gestao', 'Gestão', 'painel', ['gestor', 'admin'], gestao);
})();
