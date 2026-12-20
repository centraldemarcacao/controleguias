-- =====================================================================
-- 04 · PAINEL DO GESTOR (indicadores, produtividade, gargalos) E ADMINISTRAÇÃO
-- Rode DEPOIS de 03. Idempotente. Nenhuma saída contém dados do paciente (só código mascarado).
-- =====================================================================

-- período em datas locais → intervalo timestamptz [ini, fim)
create or replace function public._periodo(p_ini date, p_fim date, out ini timestamptz, out fim timestamptz)
language plpgsql stable set search_path = public as $$
begin
  if p_ini is null or p_fim is null or p_fim < p_ini or p_fim - p_ini > 366 then
    raise exception 'Período inválido (máximo de 366 dias).';
  end if;
  ini := (p_ini::text || ' 00:00')::timestamp at time zone public._fuso();
  fim := ((p_fim + 1)::text || ' 00:00')::timestamp at time zone public._fuso();
end $$;

-- ---------------------------------------------------------------------
-- 1. RESUMO (cartões do topo)
-- ---------------------------------------------------------------------
create or replace function public.painel_resumo() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v jsonb;
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  select jsonb_build_object(
    'ativas',            count(*) filter (where current_status <> 'concluida'),
    'em_transito',       count(*) filter (where current_status = 'em_transito'),
    'extraviadas',       count(*) filter (where current_status = 'extraviada_suspeita'),
    'sla_estourado',     count(*) filter (where limite_horas is not null and horas_parada > limite_horas),
    'vencendo',          count(*) filter (where current_status <> 'concluida' and dias_para_vencer between 0 and coalesce(nullif(public._param('validade_aviso_dias', '7'), '')::int, 7)),
    'vencidas',          count(*) filter (where current_status <> 'concluida' and dias_para_vencer < 0),
    'saldo_zerado',      count(*) filter (where current_status <> 'concluida' and guide_type = 'treatment' and remaining_sessions = 0),
    'ciclo_quimio',      count(*) filter (where cycle_custody),
    'concluidas_30d',    count(*) filter (where current_status = 'concluida' and closed_at > now() - interval '30 days'),
    'por_setor', (select coalesce(jsonb_object_agg(sector_code, n), '{}'::jsonb) from (select sector_code, count(*) n from public.v_guias_custodia where current_status <> 'concluida' group by 1) q),
    'por_status', (select coalesce(jsonb_object_agg(current_status, n), '{}'::jsonb) from (select current_status, count(*) n from public.v_guias_custodia group by 1) q),
    'alertas', (select coalesce(jsonb_object_agg(severity, n), '{}'::jsonb) from (select severity, count(*) n from public.guide_alerts where resolved_at is null group by 1) q)
  ) into v from public.v_guias_custodia;
  return v;
end $$;

-- ---------------------------------------------------------------------
-- 2. PRODUTIVIDADE por setor e por usuário
-- ---------------------------------------------------------------------
create or replace function public.painel_produtividade(p_ini date, p_fim date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare p record;
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  select * into p from public._periodo(p_ini, p_fim);
  return jsonb_build_object(
    'por_usuario', coalesce((select jsonb_agg(to_jsonb(x) order by x.total desc, x.usuario) from (
        select m.actor_name as usuario, coalesce(s.code, '—') as setor, count(*)::int as total,
               count(*) filter (where m.action = 'create')::int as criadas,
               count(*) filter (where m.action = 'dispatch')::int as despachos,
               count(*) filter (where m.action in ('receive', 'return_confirm'))::int as recebimentos,
               count(*) filter (where m.action = 'session_consume')::int as sessoes,
               count(*) filter (where m.action = 'close')::int as fechamentos,
               count(*) filter (where m.action in ('mark_missing', 'mark_found'))::int as extravios
          from public.guide_movements m left join public.perfis pf on pf.user_id = m.actor_user_id left join public.sectors s on s.id = pf.sector_id
         where m.created_at >= p.ini and m.created_at < p.fim group by 1, 2) x), '[]'::jsonb),
    'por_setor', coalesce((select jsonb_agg(to_jsonb(x) order by x.total desc) from (
        select coalesce(s.code, '—') as setor, count(*)::int as total,
               count(*) filter (where m.action = 'dispatch')::int as despachos,
               count(*) filter (where m.action in ('receive', 'return_confirm'))::int as recebimentos,
               count(*) filter (where m.action = 'session_consume')::int as sessoes
          from public.guide_movements m left join public.perfis pf on pf.user_id = m.actor_user_id left join public.sectors s on s.id = pf.sector_id
         where m.created_at >= p.ini and m.created_at < p.fim group by 1) x), '[]'::jsonb),
    'por_dia', coalesce((select jsonb_agg(to_jsonb(x) order by x.dia) from (
        select (m.created_at at time zone public._fuso())::date as dia, count(*)::int as total,
               count(*) filter (where m.action in ('receive', 'return_confirm'))::int as recebimentos,
               count(*) filter (where m.action = 'session_consume')::int as sessoes
          from public.guide_movements m where m.created_at >= p.ini and m.created_at < p.fim group by 1) x), '[]'::jsonb));
end $$;

-- ---------------------------------------------------------------------
-- 3. TEMPO MÉDIO DE CUSTÓDIA (por setor) E TRÂNSITO (de → para)
--    Custódia = do recebimento/criação/localização até o próximo despacho, fechamento ou extravio.
-- ---------------------------------------------------------------------
create or replace function public.painel_tempo_custodia(p_ini date, p_fim date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare p record;
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  select * into p from public._periodo(p_ini, p_fim);
  return jsonb_build_object(
    'custodia', coalesce((select jsonb_agg(to_jsonb(x) order by x.media_horas desc) from (
        select s.code as setor, count(*)::int as segmentos, round(avg(h)::numeric, 1) as media_horas,
               round((percentile_cont(0.5) within group (order by h))::numeric, 1) as mediana_horas,
               round((percentile_cont(0.9) within group (order by h))::numeric, 1) as p90_horas, round(max(h)::numeric, 1) as max_horas
          from (select i.to_sector_id, extract(epoch from (f.created_at - i.created_at)) / 3600.0 as h
                  from public.guide_movements i
                  join lateral (select o.created_at from public.guide_movements o
                                 where o.guide_id = i.guide_id and o.id > i.id and o.action in ('dispatch', 'close', 'mark_missing')
                                 order by o.id limit 1) f on true
                 where i.action in ('create', 'receive', 'return_confirm', 'mark_found') and f.created_at >= p.ini and f.created_at < p.fim) seg
          join public.sectors s on s.id = seg.to_sector_id group by s.code) x), '[]'::jsonb),
    'transito', coalesce((select jsonb_agg(to_jsonb(x) order by x.media_horas desc) from (
        select sf.code as de, st.code as para, count(*)::int as n, round(avg(h)::numeric, 2) as media_horas, round(max(h)::numeric, 2) as max_horas
          from (select d.from_sector_id, d.to_sector_id, extract(epoch from (r.created_at - d.created_at)) / 3600.0 as h
                  from public.guide_movements d
                  join lateral (select o.created_at from public.guide_movements o
                                 where o.guide_id = d.guide_id and o.id > d.id and o.action in ('receive', 'return_confirm', 'dispatch_cancel', 'mark_missing')
                                   and o.action in ('receive', 'return_confirm')
                                 order by o.id limit 1) r on true
                 where d.action = 'dispatch' and r.created_at >= p.ini and r.created_at < p.fim) t
          join public.sectors sf on sf.id = t.from_sector_id join public.sectors st on st.id = t.to_sector_id group by 1, 2) x), '[]'::jsonb));
end $$;

-- ---------------------------------------------------------------------
-- 4. GARGALOS: "onde as guias travam" (situação atual + histórico de alertas)
-- ---------------------------------------------------------------------
create or replace function public.painel_gargalos(p_dias int default 30) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_ini timestamptz := now() - make_interval(days => greatest(1, least(coalesce(p_dias, 30), 366)));
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  return jsonb_build_object(
    'agora', coalesce((select jsonb_agg(to_jsonb(x) order by x.pontuacao desc) from (
        select s.code as setor, s.name as nome,
               count(*) filter (where g.current_status <> 'concluida')::int as guias_agora,
               count(*) filter (where g.limite_horas is not null and g.horas_parada > g.limite_horas)::int as sla_estourado,
               count(*) filter (where g.current_status = 'em_transito')::int as em_transito_saindo,
               round(coalesce(max(g.horas_parada) filter (where g.current_status not in ('concluida') and not g.cycle_custody), 0)::numeric, 1) as mais_antiga_horas,
               (count(*) filter (where g.limite_horas is not null and g.horas_parada > g.limite_horas) * 3
                + count(*) filter (where g.current_status = 'extraviada_suspeita') * 5)::int as pontuacao
          from public.sectors s left join public.v_guias_custodia g on g.current_sector_id = s.id where s.active group by s.code, s.name) x), '[]'::jsonb),
    'alertas_periodo', coalesce((select jsonb_agg(to_jsonb(x) order by x.n desc) from (
        select coalesce(s.code, '—') as setor, a.kind, count(*)::int as n
          from public.guide_alerts a left join public.sectors s on s.id = a.sector_id
         where a.created_at >= v_ini and a.kind <> 'pendencia_manual' group by 1, 2) x), '[]'::jsonb),
    'top_guias_paradas', coalesce((select jsonb_agg(to_jsonb(x)) from (
        select g.id, g.guide_number, g.patient_mask, g.guide_type, g.sector_code, g.current_status, g.current_holder_name, g.horas_parada, g.limite_horas
          from public.v_guias_custodia g
         where g.current_status not in ('concluida') and not (g.cycle_custody and g.open_session_at is null) and g.sector_code <> 'CENTRAL'
         order by g.horas_parada desc limit 10) x), '[]'::jsonb));
end $$;

-- quem está com quantas guias (para cobrar a devolução/recebimento)
create or replace function public.painel_custodia_por_pessoa() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.guias desc) from (
    select g.current_holder_name as responsavel, g.sector_code as setor, count(*)::int as guias,
           count(*) filter (where g.guide_type = 'treatment')::int as tratamento,
           count(*) filter (where g.guide_type = 'consultation')::int as consulta,
           count(*) filter (where g.current_status = 'em_transito')::int as em_transito,
           round(max(g.horas_parada)::numeric, 1) as mais_antiga_horas
      from public.v_guias_custodia g where g.current_status not in ('concluida') group by 1, 2) x), '[]'::jsonb);
end $$;

-- ---------------------------------------------------------------------
-- 5. RELATÓRIOS E AUDITORIA
-- ---------------------------------------------------------------------
-- movimentações no período (sem dados do paciente), para exportar em CSV/XLSX
create or replace function public.relatorio_movimentacoes(p_ini date, p_fim date, p_setor text default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare p record; v_set text := nullif(upper(p_setor), '');
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  select * into p from public._periodo(p_ini, p_fim);
  return coalesce((select jsonb_agg(jsonb_build_object(
      'quando', m.created_at, 'guia', g.guide_number, 'codigo_paciente', g.patient_mask, 'tipo', g.guide_type, 'acao', m.action,
      'de', sf.code, 'para', st.code, 'entregue_por', m.handed_over_by, 'recebido_por', m.received_by, 'executado_por', m.actor_name,
      'sessao', m.session_delta, 'metodo', m.confirm_method, 'assinatura', m.signature_ref, 'status_depois', m.status_after, 'notas', m.notes) order by m.id)
    from (select * from public.guide_movements where created_at >= p.ini and created_at < p.fim order by id limit 20000) m
    join public.guides g on g.id = m.guide_id left join public.sectors sf on sf.id = m.from_sector_id left join public.sectors st on st.id = m.to_sector_id
   where v_set is null or sf.code = v_set or st.code = v_set), '[]'::jsonb);
end $$;

create or replace function public.painel_auditoria(p_limite int default 200, p_guia bigint default null) returns jsonb
language plpgsql stable set search_path = public as $$
begin
  if public.meu_papel() not in ('gestor', 'admin') then raise exception 'Seu perfil não consulta a auditoria.' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(to_jsonb(x) order by x.id desc) from (
    select id, ocorrido_em, usuario_nome, acao, guide_id, detalhes from public.auditoria
     where p_guia is null or guide_id = p_guia order by id desc limit greatest(1, least(coalesce(p_limite, 200), 1000))) x), '[]'::jsonb);
end $$;

-- ---------------------------------------------------------------------
-- 6. ADMINISTRAÇÃO (gestor/admin): usuários, PIN, parâmetros, SLA dos setores
-- ---------------------------------------------------------------------
create or replace function public.painel_usuarios() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['gestor', 'admin']);
  return coalesce((select jsonb_agg(jsonb_build_object('user_id', p.user_id, 'nome', p.nome, 'email', p.email, 'papel', p.papel,
      'setor', s.code, 'ativo', p.ativo, 'pin_definido', p.pin_hash is not null, 'bloqueado', p.pin_bloqueado_ate is not null and p.pin_bloqueado_ate > now())
      order by p.ativo desc, p.nome) from public.perfis p left join public.sectors s on s.id = p.sector_id), '[]'::jsonb);
end $$;

create or replace function public.painel_definir_pin(p_user uuid, p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['gestor', 'admin']); v_nome text;
begin
  if p_pin is null or p_pin !~ '^\d{4,6}$' then raise exception 'O PIN deve ter de 4 a 6 dígitos numéricos.'; end if;
  update public.perfis set pin_hash = crypt(p_pin, gen_salt('bf', 10)), deve_trocar_pin = true, pin_falhas = 0, pin_bloqueado_ate = null
   where user_id = p_user returning nome into v_nome;
  if v_nome is null then raise exception 'Usuário não encontrado.'; end if;
  perform public._auditar(a.user_id, a.nome, 'PIN_REDEFINIDO', null, jsonb_build_object('usuario', v_nome));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.painel_ativar_usuario(p_user uuid, p_ativo boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['gestor', 'admin']); v_nome text;
begin
  if p_user = a.user_id then raise exception 'Você não pode desativar o próprio acesso.'; end if;
  update public.perfis set ativo = coalesce(p_ativo, true) where user_id = p_user returning nome into v_nome;
  if v_nome is null then raise exception 'Usuário não encontrado.'; end if;
  perform public._auditar(a.user_id, a.nome, case when p_ativo then 'PERFIL_ATIVADO' else 'PERFIL_DESATIVADO' end, null, jsonb_build_object('usuario', v_nome));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.painel_parametros() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public._exigir_perfil(array['gestor', 'admin']);
  return jsonb_build_object(
    'parametros', coalesce((select jsonb_agg(jsonb_build_object('chave', chave, 'valor', valor, 'descricao', descricao) order by chave) from public.parametros), '[]'::jsonb),
    'setores', coalesce((select jsonb_agg(jsonb_build_object('code', code, 'name', name, 'sla_hours', sla_hours, 'active', active) order by id) from public.sectors), '[]'::jsonb));
end $$;

create or replace function public.painel_salvar_parametro(p_chave text, p_valor text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['admin']); v text := btrim(coalesce(p_valor, ''));
begin
  if not exists (select 1 from public.parametros where chave = p_chave) then raise exception 'Parâmetro desconhecido.'; end if;
  if p_chave in ('mfa_gestor_obrigatorio', 'pin_obrigatorio_transferencia', 'pin_obrigatorio_sessao', 'assinatura_obrigatoria') then
    if v not in ('true', 'false') then raise exception 'Use true ou false.'; end if;
  elsif p_chave = 'fim_turnos' then
    if v !~ '^([01]?\d|2[0-3]):[0-5]\d(,([01]?\d|2[0-3]):[0-5]\d){0,5}$' then raise exception 'Use horários HH:MM separados por vírgula (ex.: 13:00,19:00).'; end if;
  elsif p_chave in ('inatividade_min', 'transito_max_horas', 'validade_aviso_dias', 'saldo_baixo_sessoes', 'suspeita_horas', 'ciclo_parado_dias') then
    if v !~ '^\d{1,4}(\.\d)?$' or v::numeric < 1 then raise exception 'Informe um número positivo.'; end if;
    if p_chave = 'inatividade_min' and v::numeric not between 5 and 1440 then raise exception 'Inatividade: de 5 a 1440 minutos.'; end if;
  else raise exception 'Parâmetro não editável.'; end if;
  update public.parametros set valor = v, atualizado_em = now() where chave = p_chave;
  perform public._auditar(a.user_id, a.nome, 'PARAMETRO_ALTERADO', null, jsonb_build_object('chave', p_chave, 'valor', v));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.painel_salvar_sla(p_setor text, p_horas numeric) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['admin']);
begin
  if p_horas is null or p_horas <= 0 or p_horas > 720 then raise exception 'SLA entre 0,5 e 720 horas.'; end if;
  update public.sectors set sla_hours = p_horas where code = upper(p_setor);
  if not found then raise exception 'Setor não encontrado.'; end if;
  perform public._auditar(a.user_id, a.nome, 'SLA_ALTERADO', null, jsonb_build_object('setor', upper(p_setor), 'horas', p_horas));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 4 $$;
insert into public.schema_versao (versao, arquivo) values (4, '04_painel_gestor.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
