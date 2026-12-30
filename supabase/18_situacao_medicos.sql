-- =====================================================================
-- 18 — Situação da guia (enviada → entregue → recebida), cadastro de médicos e filtros novos em "Guias enviadas".
-- =====================================================================
alter table public.guides add column if not exists situacao text not null default 'enviada';
alter table public.guides add column if not exists situacao_em timestamptz;
alter table public.guides add column if not exists situacao_por text;
do $mig$ begin
  if not exists (select 1 from pg_constraint where conname = 'guides_situacao_check') then
    alter table public.guides add constraint guides_situacao_check check (situacao in ('enviada', 'entregue', 'recebida'));
  end if;
end $mig$;

create table if not exists public.medicos (
  id        bigint generated always as identity primary key,
  nome      text not null check (length(btrim(nome)) between 2 and 80),
  nome_norm text generated always as (public._norm_nome(nome)) stored,
  ativo     boolean not null default true,
  criado_em timestamptz not null default now(),
  unique (nome_norm)
);
alter table public.medicos enable row level security;
revoke all on public.medicos from anon, authenticated;

-- médicos já usados em guias entram no cadastro
insert into public.medicos (nome)
select distinct on (public._norm_nome(medico)) medico from public.guides where medico is not null and btrim(medico) <> ''
order by public._norm_nome(medico), id on conflict do nothing;

create or replace function public._medico_registrar(p_nome text) returns void language plpgsql security definer set search_path = public as $$
begin
  if p_nome is null or length(btrim(p_nome)) < 2 then return; end if;
  insert into public.medicos (nome) values (btrim(p_nome)) on conflict (nome_norm) do nothing;
end $$;

create or replace function public.medicos_listar(p_somente_ativos boolean default false) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  return coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'nome', m.nome, 'ativo', m.ativo,
            'guias', (select count(*) from public.guides g where g.excluida_em is null and public._norm_nome(g.medico) = m.nome_norm)) order by m.nome_norm)
          from public.medicos m where (not p_somente_ativos or m.ativo)), '[]'::jsonb);
end $$;

create or replace function public.medico_salvar(p_id bigint, p_nome text, p_ativo boolean default true) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'admin']);
        v_nome text := public._titulo_ptbr(btrim(coalesce(p_nome, ''))); m public.medicos%rowtype;
begin
  if length(v_nome) not between 2 and 80 then raise exception 'Informe o nome do médico (2 a 80 caracteres).'; end if;
  if exists (select 1 from public.medicos where nome_norm = public._norm_nome(v_nome) and id is distinct from p_id) then
    raise exception 'Já existe um médico chamado "%".', v_nome;
  end if;
  if p_id is null then
    insert into public.medicos (nome, ativo) values (v_nome, coalesce(p_ativo, true)) returning * into m;
  else
    update public.medicos set nome = v_nome, ativo = coalesce(p_ativo, ativo) where id = p_id returning * into m;
    if not found then raise exception 'Médico não encontrado.'; end if;
  end if;
  perform public._auditar(a.user_id, a.nome, case when p_id is null then 'MEDICO_CRIADO' else 'MEDICO_EDITADO' end, null, jsonb_build_object('medico_id', m.id, 'ativo', m.ativo));
  return jsonb_build_object('ok', true, 'medico', jsonb_build_object('id', m.id, 'nome', m.nome, 'ativo', m.ativo));
end $$;

create or replace function public.medico_excluir(p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'admin']);
begin
  delete from public.medicos where id = p_id;
  if not found then raise exception 'Médico não encontrado.'; end if;
  perform public._auditar(a.user_id, a.nome, 'MEDICO_EXCLUIDO', null, jsonb_build_object('medico_id', p_id));
  return jsonb_build_object('ok', true);
end $$;

-- marca guias como entregues/recebidas (ou volta para "enviada"); só o Controle de Guias
create or replace function public.guia_situacao(p_guide_ids bigint[], p_situacao text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias']); n int;
begin
  if p_situacao is null or p_situacao not in ('enviada', 'entregue', 'recebida') then raise exception 'Situação inválida.'; end if;
  if p_guide_ids is null or coalesce(array_length(p_guide_ids, 1), 0) = 0 then raise exception 'Escolha pelo menos uma guia.'; end if;
  if array_length(p_guide_ids, 1) > 200 then raise exception 'Máximo de 200 guias por vez.'; end if;
  update public.guides set situacao = p_situacao, situacao_em = case when p_situacao = 'enviada' then null else now() end,
         situacao_por = case when p_situacao = 'enviada' then null else a.nome end
   where id = any (p_guide_ids) and excluida_em is null and situacao is distinct from p_situacao;
  get diagnostics n = row_count;
  perform public._auditar(a.user_id, a.nome, 'GUIA_SITUACAO', null, jsonb_build_object('situacao', p_situacao, 'guias', n));
  return jsonb_build_object('ok', true, 'atualizadas', n);
end $$;

-- Guias enviadas: filtros por médico, situação e data do atendimento; devolve também os dados para repetir a guia
create or replace function public.guias_enviadas(p_filtros jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_q text := public._norm_nome(coalesce(p_filtros ->> 'q', '')); v_conv bigint := nullif(p_filtros ->> 'convenio_id', '')::bigint;
        v_dest bigint := nullif(p_filtros ->> 'destinatario_id', '')::bigint; v_med text := public._norm_nome(coalesce(p_filtros ->> 'medico', ''));
        v_sit text := nullif(p_filtros ->> 'situacao', '');
        v_de date := case when coalesce(p_filtros ->> 'atend_de', '') ~ '^\d{4}-\d{2}-\d{2}$' then (p_filtros ->> 'atend_de')::date end;
        v_ate date := case when coalesce(p_filtros ->> 'atend_ate', '') ~ '^\d{4}-\d{2}-\d{2}$' then (p_filtros ->> 'atend_ate')::date end;
        v_total int; v_itens jsonb; v_resumo jsonb;
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  with base as (
    select g.id, g.guide_number, g.patient_name, g.convenio_id, coalesce(cv.nome, g.payer_name, g.payer_type) as convenio, g.guide_type, g.medico,
           g.data_atendimento, g.situacao, g.situacao_em, g.situacao_por, r.destinatario_nome, r.enviado_por_nome, coalesce(r.enviado_em, g.created_at) as enviado_em, g.remessa_id
      from public.guides g left join public.remessas r on r.id = g.remessa_id left join public.convenios cv on cv.id = g.convenio_id
     where g.excluida_em is null and (v_q = '' or g.patient_search like '%' || v_q || '%')
       and (v_conv is null or g.convenio_id = v_conv) and (v_dest is null or r.destinatario_id = v_dest)
       and (v_med = '' or public._norm_nome(g.medico) like '%' || v_med || '%')
       and (v_de is null or g.data_atendimento >= v_de) and (v_ate is null or g.data_atendimento <= v_ate)),
  sel as (select * from base where v_sit is null or situacao = v_sit),
  lim as (select * from sel order by id desc limit 200)
  select (select count(*) from sel),
         (select coalesce(jsonb_agg(jsonb_build_object('id', l.id, 'numero', l.guide_number, 'paciente', l.patient_name, 'convenio_id', l.convenio_id, 'convenio', l.convenio,
            'tipo', case l.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end, 'medico', l.medico, 'data_atendimento', l.data_atendimento,
            'situacao', l.situacao, 'situacao_em', l.situacao_em, 'situacao_por', l.situacao_por,
            'destinatario', l.destinatario_nome, 'enviado_por', l.enviado_por_nome, 'enviado_em', l.enviado_em, 'remessa_id', l.remessa_id) order by l.id desc), '[]'::jsonb) from lim l),
         jsonb_build_object('enviada', (select count(*) from base where situacao = 'enviada'), 'entregue', (select count(*) from base where situacao = 'entregue'),
                            'recebida', (select count(*) from base where situacao = 'recebida'))
    into v_total, v_itens, v_resumo;
  return jsonb_build_object('total', v_total, 'itens', v_itens, 'resumo', v_resumo);
end $$;

-- remessa: médicos digitados entram no cadastro; remessas_recentes devolve a situação de cada guia
do $mig$
declare x jsonb; def text;
begin
  for x in select * from jsonb_array_elements(jsonb_build_array(
    jsonb_build_object('f', 'public.remessa_enviar(bigint,jsonb,text)',
      'a', $a$perform public._pos_movimento(g.id);$a$,
      'n', $a$perform public._pos_movimento(g.id);
    perform public._medico_registrar(g.medico);$a$),
    jsonb_build_object('f', 'public.remessas_recentes(integer)',
      'a', $a$'medico', g.medico, 'data_atendimento', g.data_atendimento)$a$,
      'n', $a$'medico', g.medico, 'data_atendimento', g.data_atendimento, 'situacao', g.situacao)$a$)
  )) loop
    def := pg_get_functiondef((x ->> 'f')::regprocedure);
    if position((x ->> 'n') in def) > 0 then continue; end if;
    if position((x ->> 'a') in def) = 0 then raise exception 'Trecho não encontrado em %: %', x ->> 'f', x ->> 'a'; end if;
    execute replace(def, x ->> 'a', x ->> 'n');
  end loop;
end $mig$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 18 $$;
insert into public.schema_versao (versao, arquivo) values (18, '18_situacao_medicos.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
