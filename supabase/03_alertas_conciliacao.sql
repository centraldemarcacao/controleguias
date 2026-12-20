-- =====================================================================
-- 03 · ALERTAS DE SLA/CICLO E CONCILIAÇÃO DE FIM DE TURNO
-- Rode DEPOIS de 02_guias.sql. Idempotente.
--
--  • _alertas_calculados(): a verdade sobre "o que está errado agora" (regras de SLA, trânsito, ciclo de quimio, validade, saldo, extravio).
--  • _sync_alertas(): grava em guide_alerts o que falta e encerra sozinho (resolution='auto') o que deixou de valer.
--  • _rotina_guias(): chamada pelo pg_cron a cada 15 min (e pelo gatilho do GitHub, se preferir): recalcula tudo e manda push.
--  • Conciliação: fila de conferência de fim de turno (quem foi o último recebedor, tempo parado) + fechamento de turno imutável.
-- Mensagens de alerta NUNCA levam dados do paciente.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. REGRAS
-- ---------------------------------------------------------------------
-- último fim de turno já ocorrido (hora local da unidade): lê "13:00,19:00" do parâmetro fim_turnos
create or replace function public._ultimo_fim_turno() returns timestamptz
language plpgsql stable security definer set search_path = public as $$
declare h text; v_dia date; v_ts timestamptz; v_melhor timestamptz;
begin
  foreach h in array string_to_array(replace(public._param('fim_turnos', '13:00,19:00'), ' ', ''), ',') loop
    continue when h !~ '^([01]?\d|2[0-3]):[0-5]\d$';
    for v_dia in select public._hoje() - 1 union all select public._hoje() loop
      v_ts := ((v_dia::text || ' ' || h)::timestamp) at time zone public._fuso();
      if v_ts <= now() and (v_melhor is null or v_ts > v_melhor) then v_melhor := v_ts; end if;
    end loop;
  end loop;
  return v_melhor;
end $$;

create or replace function public._alertas_calculados(p_guide bigint default null)
returns table (guide_id bigint, kind text, severity text, sector_id bigint, message text)
language plpgsql stable security definer set search_path = public as $$
declare v_transito numeric := coalesce(nullif(public._param('transito_max_horas', '4'), '')::numeric, 4);
        v_susp numeric := coalesce(nullif(public._param('suspeita_horas', '24'), '')::numeric, 24);
        v_aviso int := coalesce(nullif(public._param('validade_aviso_dias', '7'), '')::int, 7);
        v_baixo int := coalesce(nullif(public._param('saldo_baixo_sessoes', '1'), '')::int, 1);
        v_ciclo int := coalesce(nullif(public._param('ciclo_parado_dias', '35'), '')::int, 35);
        v_fim timestamptz := public._ultimo_fim_turno();
begin
  return query
  with g as (
    select x.*, s.code as scode, s.name as sname, s.sla_hours,
           extract(epoch from (now() - x.last_moved_at)) / 3600.0 as h_parada,
           extract(epoch from (now() - x.dispatched_at)) / 3600.0 as h_transito,
           extract(epoch from (now() - x.open_session_at)) / 3600.0 as h_sessao,
           (select name from public.sectors d where d.id = x.dispatch_to_sector_id) as dname
      from public.guides x join public.sectors s on s.id = x.current_sector_id
     where x.current_status <> 'concluida' and (p_guide is null or x.id = p_guide))
  -- trânsito parado: o DESTINO é quem precisa agir
  select g.id, 'transito_parado', case when g.h_transito > 2 * v_transito then 'critico' else 'atencao' end, g.dispatch_to_sector_id,
         format('Guia %s despachada por %s para %s e ainda não recebida (limite %sh).', g.guide_number, g.dispatched_by_name, g.dname, v_transito)
    from g where g.current_status = 'em_transito' and g.h_transito > v_transito
  union all
  -- SLA do setor (fora trânsito, extravio, ciclo sem sessão aberta e a sessão aberta, que tem regra própria)
  select g.id, 'sla_estourado', case when g.h_parada > 2 * g.sla_hours then 'critico' else 'atencao' end, g.current_sector_id,
         format('Guia %s parada em %s com %s acima do limite de %sh do setor.', g.guide_number, g.sname, g.current_holder_name, g.sla_hours::numeric(6,1))
    from g where g.current_status not in ('em_transito', 'extraviada_suspeita') and not g.cycle_custody and g.h_parada > g.sla_hours
  union all
  select g.id, 'sessao_sem_baixa', case when g.h_sessao > 2 * g.sla_hours then 'critico' else 'atencao' end, g.current_sector_id,
         format('Check-in de sessão da guia %s sem baixa acima do turno (%sh). Registrar a baixa ou devolver.', g.guide_number, g.sla_hours::numeric(6,1))
    from g where g.cycle_custody and g.open_session_at is not null and g.h_sessao > g.sla_hours
  union all
  select g.id, 'ciclo_parado', 'atencao', g.current_sector_id,
         format('Guia %s em custódia de ciclo sem sessão há mais de %s dias (saldo %s). Conferir se continua o tratamento.', g.guide_number, v_ciclo, g.total_sessions - g.used_sessions)
    from g where g.cycle_custody and g.open_session_at is null and g.total_sessions - g.used_sessions > 0
             and greatest(coalesce(g.last_session_at, g.last_moved_at), g.last_moved_at) < now() - make_interval(days => v_ciclo)
  union all
  select g.id, 'saldo_zerado', 'atencao', g.current_sector_id,
         format('Guia %s com saldo de sessões ZERADO: devolver à Central para fechamento/renovação.', g.guide_number)
    from g where g.guide_type = 'treatment' and g.total_sessions - g.used_sessions = 0
  union all
  select g.id, 'saldo_baixo', 'info', g.current_sector_id,
         format('Guia %s com %s sessão(ões) restante(s): providenciar renovação.', g.guide_number, g.total_sessions - g.used_sessions)
    from g where g.guide_type = 'treatment' and g.total_sessions - g.used_sessions between 1 and v_baixo
  union all
  select g.id, 'guia_vencida', case when g.guide_type = 'treatment' and g.total_sessions - g.used_sessions > 0 then 'critico' else 'atencao' end, g.current_sector_id,
         format('Guia %s VENCIDA em %s.', g.guide_number, public._fmt_data(g.valid_until))
    from g where g.valid_until is not null and g.valid_until < public._hoje()
  union all
  select g.id, 'validade_proxima', 'atencao', g.current_sector_id,
         format('Guia %s vence em %s.', g.guide_number, public._fmt_data(g.valid_until))
    from g where g.valid_until is not null and g.valid_until >= public._hoje() and g.valid_until - public._hoje() <= v_aviso
  union all
  -- paradas onde a guia só deveria estar de passagem (Recepção e Quimio fora de custódia de ciclo)
  select g.id, 'parada_longa', 'critico', g.current_sector_id,
         format('Guia %s parada há mais de %sh fora da Central (%s, com %s). Conferir fisicamente; se não achar, marcar como extraviada.', g.guide_number, v_susp::numeric(6,1), g.sname, g.current_holder_name)
    from g where g.scode in ('RECEPCAO', 'QUIMIO') and not g.cycle_custody and g.current_status not in ('em_transito', 'extraviada_suspeita') and g.h_parada > v_susp
  union all
  select g.id, 'extraviada_suspeita', 'critico', (select id from public.sectors where code = 'CENTRAL'),
         format('Guia %s marcada como EXTRAVIADA (suspeita). Último responsável: %s em %s.', g.guide_number, g.current_holder_name, g.sname)
    from g where g.current_status = 'extraviada_suspeita'
  union all
  -- fora da Central desde antes do último fim de turno e sem movimentação depois dele
  select g.id, 'fim_turno_sem_retorno', 'atencao', g.current_sector_id,
         format('Guia %s ficou em %s (com %s) após o fim do turno das %s sem retorno à Central.', g.guide_number, g.sname, g.current_holder_name,
                to_char(v_fim at time zone public._fuso(), 'HH24:MI'))
    from g where v_fim is not null and g.last_moved_at <= v_fim
             and ((g.scode in ('RECEPCAO', 'QUIMIO') and (not g.cycle_custody or g.open_session_at is not null)) or g.current_status = 'em_transito')
             and g.current_status <> 'extraviada_suspeita';
end $$;

-- ---------------------------------------------------------------------
-- 2. SINCRONIA (cria o que falta, encerra o que deixou de valer)
-- ---------------------------------------------------------------------
create or replace function public._sync_alertas(p_guide bigint default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_novos int := 0; v_resolvidos int := 0;
begin
  with ins as (
    insert into public.guide_alerts (guide_id, kind, severity, sector_id, message)
    select c.guide_id, c.kind, c.severity, c.sector_id, c.message from public._alertas_calculados(p_guide) c
    on conflict (guide_id, kind) where resolved_at is null do update
      set severity = excluded.severity, message = excluded.message, sector_id = excluded.sector_id,
          email_status = case when public.guide_alerts.severity is distinct from excluded.severity then 'pendente' else public.guide_alerts.email_status end,
          push_enviado_em = case when public.guide_alerts.severity is distinct from excluded.severity then null else public.guide_alerts.push_enviado_em end
      where public.guide_alerts.severity is distinct from excluded.severity or public.guide_alerts.message is distinct from excluded.message
         or public.guide_alerts.sector_id is distinct from excluded.sector_id
    returning (xmax = 0) as inserido)
  select count(*) filter (where inserido) into v_novos from ins;

  with res as (
    update public.guide_alerts a set resolved_at = now(), resolution = 'auto'
     where a.resolved_at is null and (p_guide is null or a.guide_id = p_guide)
       and ((a.kind <> 'pendencia_manual' and not exists (select 1 from public._alertas_calculados(a.guide_id) c where c.kind = a.kind))
            or exists (select 1 from public.guides g where g.id = a.guide_id and g.current_status = 'concluida'))
    returning 1)
  select count(*) into v_resolvidos from res;
  return jsonb_build_object('novos', v_novos, 'resolvidos', v_resolvidos);
end $$;

-- ---------------------------------------------------------------------
-- 3. LEITURA E RESOLUÇÃO MANUAL
-- ---------------------------------------------------------------------
-- alertas abertos. Recepção/Quimio/Central veem os do próprio setor (e os que ele precisa tratar); gestor/admin veem todos.
create or replace function public.alertas_listar(p_filtros jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable set search_path = public as $$
declare f jsonb := coalesce(p_filtros, '{}'::jsonb); v_papel text := public.meu_papel(); v_meu bigint := public.meu_setor();
        v_setor text := nullif(upper(f ->> 'setor'), ''); v_sev text := nullif(f ->> 'severidade', ''); v_todos boolean := coalesce((f ->> 'todos')::boolean, false);
begin
  if v_papel is null then raise exception 'Acesso negado.' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', a.id, 'kind', a.kind, 'severity', a.severity, 'message', a.message, 'created_at', a.created_at,
      'sector_code', s.code, 'sector_name', s.name,
      'guia', jsonb_build_object('id', g.id, 'guide_number', g.guide_number, 'patient_mask', g.patient_mask, 'guide_type', g.guide_type,
                                 'sector_code', g.sector_code, 'current_status', g.current_status, 'current_holder_name', g.current_holder_name,
                                 'horas_parada', g.horas_parada)
    ) order by case a.severity when 'critico' then 0 when 'atencao' then 1 else 2 end, a.created_at)
    from public.guide_alerts a
    join public.v_guias_custodia g on g.id = a.guide_id
    left join public.sectors s on s.id = a.sector_id
   where a.resolved_at is null
     and (v_sev is null or a.severity = v_sev)
     and (v_setor is null or s.code = v_setor)
     and (v_papel in ('gestor', 'admin') or v_todos or a.sector_id = v_meu or g.current_sector_id = v_meu)), '[]'::jsonb);
end $$;

-- só pendências informadas manualmente se resolvem à mão; as demais somem quando a causa é tratada
create or replace function public.alerta_resolver(p_alerta bigint, p_nota text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(); r public.guide_alerts%rowtype;
begin
  select * into r from public.guide_alerts where id = p_alerta for update;
  if not found or r.resolved_at is not null then raise exception 'Alerta não encontrado ou já resolvido.'; end if;
  if r.kind <> 'pendencia_manual' then
    raise exception 'Este alerta é automático e some sozinho quando a causa for resolvida (movimente ou ajuste a guia).';
  end if;
  if length(btrim(coalesce(p_nota, ''))) < 3 then raise exception 'Informe como a pendência foi resolvida.'; end if;
  update public.guide_alerts set resolved_at = now(), resolved_by = a.user_id, resolution = 'manual', resolution_note = left(btrim(p_nota), 300) where id = r.id;
  perform public._auditar(a.user_id, a.nome, 'ALERTA_RESOLVIDO', r.guide_id, jsonb_build_object('alerta', r.id, 'kind', r.kind));
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- 4. CONCILIAÇÃO DE FIM DE TURNO
-- ---------------------------------------------------------------------
create table if not exists public.turno_fechamentos (
  id               bigint generated always as identity primary key,
  fechado_em       timestamptz not null default now(),
  fechado_por      uuid not null,
  fechado_por_nome text not null,
  sector_scope     bigint references public.sectors(id),          -- null = todos os setores
  observacao       text check (observacao is null or length(observacao) <= 500),
  total_fila       int not null,
  localizadas      int not null,
  nao_localizadas  int not null,
  nao_conferidas   int not null,
  snapshot         jsonb not null
);
alter table public.turno_fechamentos enable row level security;
drop policy if exists turno_ler on public.turno_fechamentos;
create policy turno_ler on public.turno_fechamentos for select to authenticated using (public.meu_papel() in ('central_guias', 'gestor', 'admin'));
revoke all on public.turno_fechamentos from anon, authenticated;
grant select on public.turno_fechamentos to authenticated;
drop trigger if exists trg_turno_imutavel on public.turno_fechamentos;
create trigger trg_turno_imutavel before update or delete on public.turno_fechamentos for each row execute function public._bloquear_alteracao();
drop trigger if exists trg_turno_sem_truncate on public.turno_fechamentos;
create trigger trg_turno_sem_truncate before truncate on public.turno_fechamentos for each statement execute function public._bloquear_alteracao();

-- Fila: tudo o que NÃO está em repouso na Central (nem concluído) e precisa de conferência física.
-- escopo: central_guias/gestor/admin = todos os setores; recepcao/quimio = só o próprio.
create or replace function public._fila_conciliacao(p_escopo bigint) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(to_jsonb(x) order by x.prioridade, x.horas_parada desc), '[]'::jsonb) from (
    select g.id as guide_id, g.guide_number, g.folder_code, g.patient_mask, g.guide_type, g.current_status, g.sector_code, g.sector_name,
           g.current_holder_name as responsavel_atual, g.horas_parada, g.dispatch_to_name, g.dispatched_by_name,
           ur.received_by as ultimo_recebedor, ur.created_at as recebido_em,
           round((extract(epoch from (now() - ur.created_at)) / 3600.0)::numeric, 1) as horas_com_ultimo_recebedor,
           g.remaining_sessions, g.cycle_custody,
           case when g.current_status = 'extraviada_suspeita' then 'extraviada'
                when g.current_status = 'em_transito' then 'em_transito'
                when g.cycle_custody and g.open_session_at is not null then 'sessao_aberta'
                when g.cycle_custody then 'ciclo_quimio'
                when g.sector_code = 'FATURAMENTO' then 'sla_estourado'
                else 'fora_da_central' end as motivo,
           case when g.current_status = 'extraviada_suspeita' then 0 when g.current_status = 'em_transito' then 1
                when g.cycle_custody and g.open_session_at is not null then 2 when g.sector_code in ('RECEPCAO', 'QUIMIO') and not g.cycle_custody then 3
                when g.sector_code = 'FATURAMENTO' then 4 else 5 end as prioridade
      from public.v_guias_custodia g
      left join lateral (select m.received_by, m.created_at from public.guide_movements m
                          where m.guide_id = g.id and m.received_by is not null order by m.id desc limit 1) ur on true
     where g.current_status <> 'concluida' and (g.sector_code <> 'CENTRAL' or g.current_status = 'em_transito')
       and (g.sector_code <> 'FATURAMENTO' or g.current_status = 'em_transito' or (g.limite_horas is not null and g.horas_parada > g.limite_horas))
       and (p_escopo is null or g.current_sector_id = p_escopo or g.dispatch_to_sector_id = p_escopo)
    union all
    -- na Central, mas marcada como extraviada ou aguardando ser localizada
    select g.id, g.guide_number, g.folder_code, g.patient_mask, g.guide_type, g.current_status, g.sector_code, g.sector_name,
           g.current_holder_name, g.horas_parada, g.dispatch_to_name, g.dispatched_by_name, ur.received_by, ur.created_at,
           round((extract(epoch from (now() - ur.created_at)) / 3600.0)::numeric, 1), g.remaining_sessions, g.cycle_custody, 'extraviada', 0
      from public.v_guias_custodia g
      left join lateral (select m.received_by, m.created_at from public.guide_movements m
                          where m.guide_id = g.id and m.received_by is not null order by m.id desc limit 1) ur on true
     where g.current_status = 'extraviada_suspeita' and g.sector_code = 'CENTRAL' and (p_escopo is null or g.current_sector_id = p_escopo)
  ) x $$;

create or replace function public.conciliacao_fila() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'recepcao', 'quimio', 'gestor', 'admin']); v_escopo bigint;
begin
  v_escopo := case when a.papel in ('recepcao', 'quimio') then a.sector_id else null end;
  return jsonb_build_object('escopo', case when v_escopo is null then 'todos' else (select code from public.sectors where id = v_escopo) end,
                            'ultimo_fim_turno', public._ultimo_fim_turno(), 'agora', now(), 'itens', public._fila_conciliacao(v_escopo));
end $$;

-- resultados: [{"guide_id": 1, "resultado": "localizada"|"nao_localizada", "nota": "..."}]
create or replace function public.turno_fechar(p_resultados jsonb, p_observacao text default null, p_pin text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'recepcao', 'quimio', 'gestor', 'admin']);
        c record; v_escopo bigint; v_fila jsonb; v_item jsonb; v_res jsonb; v_snap jsonb := '[]'::jsonb; v_r text; v_nota text;
        v_loc int := 0; v_nao int := 0; v_sem int := 0; g public.guides%rowtype; v_id bigint; v_total int;
begin
  v_escopo := case when a.papel in ('recepcao', 'quimio') then a.sector_id else null end;
  select * into c from public._confirmar(a.user_id, p_pin, public._param('pin_obrigatorio_transferencia', 'true') = 'true');
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  v_fila := public._fila_conciliacao(v_escopo);
  v_total := jsonb_array_length(v_fila);
  for v_item in select * from jsonb_array_elements(v_fila) loop
    select r into v_res from jsonb_array_elements(coalesce(p_resultados, '[]'::jsonb)) r where (r ->> 'guide_id')::bigint = (v_item ->> 'guide_id')::bigint limit 1;
    v_r := coalesce(v_res ->> 'resultado', 'nao_conferida'); v_nota := nullif(btrim(v_res ->> 'nota'), '');
    if v_r not in ('localizada', 'nao_localizada', 'nao_conferida') then raise exception 'Resultado inválido: %.', v_r; end if;
    if v_r = 'nao_localizada' then
      g := public._travar_guia((v_item ->> 'guide_id')::bigint);
      if g.current_status <> 'extraviada_suspeita' then
        perform public._marcar_extravio(a, g, c.metodo, coalesce(v_nota, 'Não localizada na conferência de fim de turno.'));
        perform public._pos_movimento(g.id);
      end if;
      v_nao := v_nao + 1;
    elsif v_r = 'localizada' then v_loc := v_loc + 1;
    else v_sem := v_sem + 1; end if;
    v_snap := v_snap || jsonb_build_array(v_item || jsonb_build_object('resultado', v_r, 'nota', v_nota));
  end loop;
  insert into public.turno_fechamentos (fechado_por, fechado_por_nome, sector_scope, observacao, total_fila, localizadas, nao_localizadas, nao_conferidas, snapshot)
  values (a.user_id, a.nome, v_escopo, nullif(btrim(p_observacao), ''), v_total, v_loc, v_nao, v_sem, v_snap) returning id into v_id;
  perform public._auditar(a.user_id, a.nome, 'TURNO_FECHADO', null, jsonb_build_object('fechamento', v_id, 'fila', v_total, 'localizadas', v_loc, 'nao_localizadas', v_nao, 'nao_conferidas', v_sem));
  return jsonb_build_object('ok', true, 'id', v_id, 'total', v_total, 'localizadas', v_loc, 'nao_localizadas', v_nao, 'nao_conferidas', v_sem);
end $$;

create or replace function public.turnos_listar(p_limite int default 30) returns jsonb
language plpgsql stable set search_path = public as $$
begin
  if public.meu_papel() not in ('central_guias', 'gestor', 'admin') then raise exception 'Seu perfil não consulta fechamentos de turno.' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'fechado_em', t.fechado_em, 'fechado_por', t.fechado_por_nome,
      'escopo', coalesce(s.code, 'TODOS'), 'observacao', t.observacao, 'total_fila', t.total_fila, 'localizadas', t.localizadas,
      'nao_localizadas', t.nao_localizadas, 'nao_conferidas', t.nao_conferidas) order by t.id desc)
    from (select * from public.turno_fechamentos order by id desc limit greatest(1, least(coalesce(p_limite, 30), 200))) t
    left join public.sectors s on s.id = t.sector_scope), '[]'::jsonb);
end $$;

create or replace function public.turno_detalhe(p_id bigint) returns jsonb
language plpgsql stable set search_path = public as $$
declare t public.turno_fechamentos%rowtype;
begin
  if public.meu_papel() not in ('central_guias', 'gestor', 'admin') then raise exception 'Seu perfil não consulta fechamentos de turno.' using errcode = '42501'; end if;
  select * into t from public.turno_fechamentos where id = p_id;
  if not found then raise exception 'Fechamento não encontrado.'; end if;
  return to_jsonb(t);
end $$;

-- ---------------------------------------------------------------------
-- 5. ROTINA AGENDADA (pg_cron) E AVISOS NO APARELHO
-- ---------------------------------------------------------------------
create or replace function public._notificar_alertas() returns int
language plpgsql security definer set search_path = public as $$
declare r record; v_emails text[]; v_n int := 0;
begin
  if to_regprocedure('public._enviar_push(text[],text,text)') is null then return 0; end if;
  for r in select a.sector_id, count(*) filter (where a.severity = 'critico') as criticos, count(*) as total,
                  array_agg(a.id) as ids
             from public.guide_alerts a
            where a.resolved_at is null and a.push_enviado_em is null and a.severity in ('atencao', 'critico')
              and a.created_at > now() - interval '12 hours'
            group by a.sector_id loop
    select array_agg(distinct p.email) into v_emails from public.perfis p
     where p.ativo and p.email is not null and (p.sector_id = r.sector_id or p.papel in ('gestor'));
    if v_emails is not null then
      execute 'select public._enviar_push($1, $2, $3)' using v_emails,
        case when r.criticos > 0 then 'Guias: pendência CRÍTICA' else 'Guias: pendências' end,
        format('%s pendência(s) de guia aguardam o seu setor. Toque para abrir.', r.total);
    end if;
    update public.guide_alerts set push_enviado_em = now() where id = any (r.ids);
    v_n := v_n + r.total;
  end loop;
  return v_n;
end $$;

create or replace function public._rotina_guias() returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_sync jsonb; v_push int;
begin
  v_sync := public._sync_alertas(null);
  v_push := public._notificar_alertas();
  return v_sync || jsonb_build_object('push', v_push);
end $$;

-- agenda a cada 15 minutos, 24 h (hospital). Sem pg_cron (testes locais) só avisa.
do $$
begin
  begin
    create extension if not exists pg_cron;
  exception when others then
    raise notice 'pg_cron indisponível (%): a rotina de alertas não foi agendada. Ative em Database > Extensions e rode de novo, ou use o workflow notificacoes.yml.', sqlerrm;
  end;
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule('controle-guias-alertas') where exists (select 1 from cron.job where jobname = 'controle-guias-alertas');
    perform cron.schedule('controle-guias-alertas', '*/15 * * * *', 'select public._rotina_guias()');
  end if;
exception when others then
  raise notice 'Não foi possível agendar a rotina: %', sqlerrm;
end $$;

-- ---------------------------------------------------------------------
-- 6. VERSÃO E PERMISSÕES
-- ---------------------------------------------------------------------
create or replace function public._versao_esperada() returns int language sql immutable as $$ select 3 $$;
insert into public.schema_versao (versao, arquivo) values (3, '03_alertas_conciliacao.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
