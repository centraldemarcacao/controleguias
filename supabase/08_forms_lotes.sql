-- =====================================================================
-- 08 · LOTES RECEBIDOS DO GOOGLE FORMS (destinatária externa, sem acesso ao sistema)
-- Rode DEPOIS de 07. Idempotente.
--
-- Fluxo: Google Forms → Apps Script (HMAC-SHA256 + timestamp + nonce) → Edge Function `forms-lote` (valida a assinatura)
--        → public._forms_ingerir_lote(...) (só service_role). A destinatária (ex.: Thalita) NUNCA tem usuário, chave anon
--        com escrita ou tela neste sistema: ela só preenche o Forms.
--
-- Minimização (LGPD): o lote guarda apenas nome do paciente + posição + vínculo opcional com a guia existente.
-- Não guarda e-mail de quem preencheu, IP, texto livre nem metadados do Forms. A auditoria global NÃO leva nomes.
-- O lote NÃO altera a custódia (Central/Recepção/Quimio/Faturamento): é um registro de entrega a uma destinatária externa.
-- =====================================================================

insert into public.parametros (chave, valor, descricao) values
  ('forms_ativo',         'true',    'Liga/desliga a ingestão de lotes do Google Forms (alterar só pelo SQL Editor).'),
  ('forms_destinatarios', 'Thalita', 'Destinatárias aceitas no Forms, separadas por vírgula (alterar só pelo SQL Editor).')
on conflict (chave) do nothing;

create table if not exists public.forms_lotes (
  id               bigint generated always as identity primary key,
  chave            text not null unique check (chave ~ '^[A-Za-z0-9_.:-]{8,100}$'),   -- idempotência (nonce/id da resposta)
  destinatario     text not null check (length(btrim(destinatario)) between 2 and 60),
  tipo             text not null default 'envio' check (tipo in ('envio', 'recebimento')),
  origem           text not null default 'google_forms',
  total_nomes      int not null check (total_nomes between 1 and 50),
  criado_em        timestamptz not null default now()
);

create table if not exists public.forms_lote_itens (
  id             bigint generated always as identity primary key,
  lote_id        bigint not null references public.forms_lotes(id),
  posicao        int not null,
  patient_name   text not null check (length(patient_name) between 3 and 120),
  patient_search text generated always as (public._norm_nome(patient_name)) stored,
  guide_id       bigint references public.guides(id),
  unique (lote_id, patient_search)
);
create index if not exists ix_lote_itens_guia on public.forms_lote_itens(guide_id) where guide_id is not null;

do $$
declare t text;
begin
  foreach t in array array['forms_lotes', 'forms_lote_itens'] loop
    execute format('drop trigger if exists trg_%1$s_imutavel on public.%1$s', t);
    execute format('create trigger trg_%1$s_imutavel before update or delete on public.%1$s
                    for each row execute function public._bloquear_alteracao()', t);
    execute format('drop trigger if exists trg_%1$s_sem_truncate on public.%1$s', t);
    execute format('create trigger trg_%1$s_sem_truncate before truncate on public.%1$s
                    for each statement execute function public._bloquear_alteracao()', t);
  end loop;
end $$;

-- Sem política e sem GRANT: o cliente só enxerga lotes por lotes_listar() (perfil Central/gestor/admin).
alter table public.forms_lotes      enable row level security;
alter table public.forms_lote_itens enable row level security;
revoke all on public.forms_lotes, public.forms_lote_itens from anon, authenticated;

-- Resumo sem nomes (é o que volta para o Apps Script)
create or replace function public._forms_lote_resumo(p_id bigint, p_duplicado boolean) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('ok', true, 'duplicado', p_duplicado, 'lote_id', l.id, 'destinatario', l.destinatario, 'tipo', l.tipo,
           'total', l.total_nomes,
           'vinculadas', (select count(*) from public.forms_lote_itens i where i.lote_id = l.id and i.guide_id is not null),
           'sem_guia',   (select count(*) from public.forms_lote_itens i where i.lote_id = l.id and i.guide_id is null))
    from public.forms_lotes l where l.id = p_id $$;

-- Ingestão (SOMENTE service_role, via Edge Function). Idempotente pela chave. Nomes inválidos são recusados (posição, sem eco do texto).
create or replace function public._forms_ingerir_lote(p_chave text, p_destinatario text, p_tipo text, p_nomes text[]) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_id bigint; v_dest text; v_n text; v_nome text; v_busca text; i int := 0; v_ok int := 0; v_rej jsonb := '[]'::jsonb;
        v_guia bigint; v_qtd int; v_vistos text[] := '{}'; v_tipo text := coalesce(nullif(btrim(p_tipo), ''), 'envio');
begin
  if public._param('forms_ativo', 'true') <> 'true' then raise exception 'Integração com o Google Forms desativada.' using errcode = '42501'; end if;
  if p_chave is null or p_chave !~ '^[A-Za-z0-9_.:-]{8,100}$' then raise exception 'Chave de idempotência inválida.'; end if;
  if v_tipo not in ('envio', 'recebimento') then raise exception 'Tipo inválido (envio ou recebimento).'; end if;
  if p_nomes is null or cardinality(p_nomes) not between 1 and 50 then raise exception 'Informe de 1 a 50 nomes.'; end if;
  select btrim(x) into v_dest from unnest(string_to_array(public._param('forms_destinatarios', ''), ',')) x
   where public._norm_nome(x) = public._norm_nome(p_destinatario) and btrim(x) <> '' limit 1;
  if v_dest is null then raise exception 'Destinatária não autorizada.' using errcode = '42501'; end if;

  insert into public.forms_lotes (chave, destinatario, tipo, total_nomes) values (p_chave, v_dest, v_tipo, cardinality(p_nomes))
    on conflict (chave) do nothing returning id into v_id;
  if v_id is null then
    return public._forms_lote_resumo((select id from public.forms_lotes where chave = p_chave), true);
  end if;

  foreach v_n in array p_nomes loop
    i := i + 1;
    begin
      v_nome := public._validar_nome_paciente(v_n); v_busca := public._norm_nome(v_nome);
      if v_busca = any (v_vistos) then raise exception 'repetido'; end if;
      v_vistos := v_vistos || v_busca;
      select count(*), min(id) into v_qtd, v_guia from public.guides where patient_search = v_busca and current_status <> 'concluida';
      insert into public.forms_lote_itens (lote_id, posicao, patient_name, guide_id) values (v_id, i, v_nome, case when v_qtd = 1 then v_guia end);
      if v_qtd = 1 then
        perform public._auditar(null, 'Google Forms', 'GUIA_LOTE_FORMS', v_guia, jsonb_build_object('lote', v_id, 'destinatario', v_dest, 'tipo', v_tipo));
      end if;
      v_ok := v_ok + 1;
    exception when others then
      v_rej := v_rej || jsonb_build_array(jsonb_build_object('posicao', i, 'motivo', case when sqlerrm = 'repetido' then 'nome repetido no lote' else 'nome inválido' end));
    end;
  end loop;
  if v_ok = 0 then raise exception 'Nenhum nome válido no lote.'; end if;
  perform public._auditar(null, 'Google Forms', 'LOTE_FORMS', null,
            jsonb_build_object('lote', v_id, 'destinatario', v_dest, 'tipo', v_tipo, 'gravados', v_ok, 'rejeitados', jsonb_array_length(v_rej)));
  return public._forms_lote_resumo(v_id, false) || jsonb_build_object('rejeitados_posicoes', v_rej, 'gravados', v_ok);
end $$;

-- Tela "Lotes (Forms)": Central/gestor/admin
create or replace function public.lotes_listar(p_limite int default 30) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  return coalesce((select jsonb_agg(x order by x.id desc) from (
    select l.id, l.criado_em, l.destinatario, l.tipo, l.total_nomes as total, (l.total_nomes - (select count(*) from public.forms_lote_itens c where c.lote_id = l.id)) as rejeitados,
           (select coalesce(jsonb_agg(jsonb_build_object('posicao', i.posicao, 'paciente', i.patient_name,
                     'guia', case when g.id is null then null else jsonb_build_object('id', g.id, 'guide_number', g.guide_number,
                             'current_status', g.current_status, 'sector_name', s.name) end) order by i.posicao), '[]'::jsonb)
              from public.forms_lote_itens i left join public.guides g on g.id = i.guide_id left join public.sectors s on s.id = g.current_sector_id
             where i.lote_id = l.id) as itens
      from public.forms_lotes l order by l.id desc limit greatest(1, least(coalesce(p_limite, 30), 100))) x), '[]'::jsonb);
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 8 $$;
insert into public.schema_versao (versao, arquivo) values (8, '08_forms_lotes.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
