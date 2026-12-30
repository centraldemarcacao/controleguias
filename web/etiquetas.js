/* Controle de Guias — página de etiquetas. Recebe os dados do sistema (postMessage, mesma origem), monta as folhas e abre a impressão. */
(() => {
  'use strict';
  const $ = (s) => document.querySelector(s);
  const MAX_FOLHA = 14;   // modelo fixo 100 x 42 mm: 2 colunas x 7 linhas por folha A4
  let renderizado = false;
  const el = (tag, cls, txt) => { const e = document.createElement(tag); if (cls) e.className = cls; if (txt != null) e.textContent = txt; return e; };

  function folha(d, itens, n, total) {
    const f = el('section', 'folha'), g = el('div', 'grade');
    itens.forEach((i) => {
      const e = el('div', 'etq');
      e.append(el('div', 'faixa', `Guia de ${(i.tipo || 'Consulta').toLowerCase()} · ${i.convenio}`), el('div', 'para', `Para: ${d.destinatario}`));
      const atend = [i.medico, i.data ? `Atendimento dia ${i.data}` : ''].filter(Boolean).join(' · ');
      if (atend) e.appendChild(el('div', 'atend', atend));
      e.appendChild(el('div', 'nome', i.paciente));
      const ln = el('div', 'ass'); ln.append(el('span', null, 'Entregue:'), el('span', null, 'Recebido:'));
      e.appendChild(ln); g.appendChild(e);
    });
    f.appendChild(g); return f;
  }

  function render(d) {
    if (renderizado || !d || !Array.isArray(d.itens) || !d.itens.length) return;
    renderizado = true;
    const folhas = $('#folhas'); folhas.textContent = '';
    const total = Math.ceil(d.itens.length / MAX_FOLHA);
    for (let n = 0; n < total; n += 1) folhas.appendChild(folha(d, d.itens.slice(n * MAX_FOLHA, (n + 1) * MAX_FOLHA), n + 1, total));
    $('#status').textContent = `${d.itens.length} etiqueta(s) para ${d.destinatario}, em ${total} folha(s) A4 (100 x 42 mm). Se a impressão não abrir, clique em Imprimir.`;
    $('#imprimir').disabled = false;
    document.title = `Etiquetas — ${d.destinatario}`;
    setTimeout(() => window.print(), 400);
  }

  window.addEventListener('message', (ev) => {
    if (ev.origin !== window.location.origin || ev.source !== window.opener) return;
    if (ev.data && ev.data.tipo === 'etiquetas') render(ev.data);
  });
  $('#imprimir').addEventListener('click', () => window.print());
  $('#fechar').addEventListener('click', () => window.close());
  if (window.opener) {
    window.opener.postMessage({ tipo: 'pronto' }, window.location.origin);
    setTimeout(() => { if (!renderizado) $('#status').textContent = 'Não recebi os dados. Feche esta aba e use "Reimprimir etiquetas" no sistema.'; }, 20000);
  } else {
    $('#status').textContent = 'Abra esta página pelo sistema (botão Enviar ou "Reimprimir etiquetas").';
  }
})();
