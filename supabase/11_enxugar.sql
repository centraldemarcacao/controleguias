-- =====================================================================
-- 11 — ENXUGAR: o sistema passa a ter um único fluxo (remessa de guias).
-- Remove custódia entre setores, alertas, conciliação, painéis, push, Google Forms, importação CSV
-- e o cadastro antigo por setor. Mantém: remessas, destinatários, convênios, exclusão lógica,
-- sincronização (planilha + e-mail), acessos, MFA, auditoria e a cadeia de hash das guias.
-- Idempotente. Os dados de guias, movimentações e auditoria NÃO são tocados.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Rotina agendada (se o pg_cron existir) e visão antiga
-- ---------------------------------------------------------------------
do $$
begin
  if to_regclass('cron.job') is not null then
    perform cron.unschedule(jobid) from cron.job where jobname = 'controle-guias-alertas';
  end if;
exception when others then
  raise notice 'pg_cron: não foi possível remover o agendamento antigo (%)', sqlerrm;
end $$;

drop view if exists public.v_guias_custodia;

-- ---------------------------------------------------------------------
-- 2. Funções legadas (por nome, qualquer assinatura)
-- ---------------------------------------------------------------------
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as assinatura from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.prokind = 'f'
              and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')
              and p.proname in (
        -- custódia entre setores
        'guia_criar', '_criar_guia', 'guia_despachar', '_despachar', 'guia_receber', 'guia_cancelar_despacho', 'guia_solicitar_retorno',
        '_solicitar_retorno', 'guia_devolver', 'guia_registrar_sessao', 'guia_reportar', '_marcar_extravio', 'guia_localizar', 'guia_fechar',
        'guia_ajustar', 'guia_buscar', 'guias_custodia', 'guia_detalhe', 'guia_assinatura', '_guia_json', '_exigir_detentor', '_destino_permitido',
        '_validar_assinatura',
        -- alertas, conciliação, turnos
        '_alert_guarda', '_alertas_calculados', '_sync_alertas', 'alertas_listar', 'alerta_resolver', '_fila_conciliacao', 'conciliacao_fila',
        'turno_fechar', 'turno_detalhe', 'turnos_listar', '_ultimo_fim_turno', '_notificar_alertas', '_rotina_guias',
        -- painéis
        'painel_resumo', 'painel_gargalos', 'painel_produtividade', 'painel_tempo_custodia', 'painel_custodia_por_pessoa', 'painel_auditoria',
        'painel_usuarios', 'painel_ativar_usuario', 'painel_definir_pin', 'painel_parametros', 'painel_salvar_parametro', 'painel_salvar_sla',
        'painel_mfa_usuarios', 'painel_resetar_mfa', 'relatorio_movimentacoes', '_periodo',
        -- importação, etiquetas antigas, cadastro antigo
        'guia_importar', 'guia_etiquetas', 'guias_recentes', '_data_flex', 'guia_registrar',
        -- push e integração por Forms
        'push_chave_publica', 'push_config_servico', 'push_registrar', 'push_remover', 'push_salvar_chaves', '_enviar_push', 'admin_preparar_push',
        'admin_definir_segredo_integracao', 'integracao_fila', 'integracao_marcar', 'integracao_verificar', '_segredo_ok',
        '_forms_ingerir_lote', '_forms_itens_guarda', '_forms_lote_resumo', 'lotes_listar') loop
    execute format('drop function if exists %s cascade', f.assinatura);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 3. Tabelas legadas
-- ---------------------------------------------------------------------
drop table if exists public.forms_lote_itens cascade;
drop table if exists public.forms_lotes cascade;
drop table if exists public.guide_alerts cascade;
drop table if exists public.turno_fechamentos cascade;
drop table if exists public.push_inscricoes cascade;
drop table if exists public.push_config cascade;
drop table if exists public.integracao_config cascade;
drop table if exists public.guide_signatures cascade;

-- Movimentações: não há mais assinatura desenhada; mantém a mesma assinatura da função.
create or replace function public._registrar_mov(
  p_g public.guides, p_action text, p_from bigint, p_to bigint,
  p_entregue text, p_entregue_uid uuid, p_recebido text, p_recebido_uid uuid,
  p_ator public.perfis, p_delta int, p_metodo text, p_png text, p_notas text, p_status_depois text, p_holder_depois text,
  p_modo_assin text default 'desenhada')
returns bigint language plpgsql security definer set search_path = public, extensions as $$
declare v_id bigint; v_selo text; v_ref text;
begin
  v_selo := encode(digest(concat_ws('|', p_g.id, p_action, p_ator.user_id, clock_timestamp()::text), 'sha256'), 'hex');
  v_ref := p_metodo || ':' || substr(v_selo, 1, 32);
  insert into public.guide_movements (guide_id, action, from_sector_id, to_sector_id, handed_over_by, handed_over_by_user_id,
         received_by, received_by_user_id, actor_user_id, actor_name, session_delta, confirm_method, signature_ref, notes,
         status_after, holder_after)
  values (p_g.id, p_action, p_from, p_to, p_entregue, p_entregue_uid, p_recebido, p_recebido_uid, p_ator.user_id, p_ator.nome,
          p_delta, p_metodo, v_ref, nullif(btrim(p_notas), ''), p_status_depois, p_holder_depois)
  returning id into v_id;
  perform public._auditar(p_ator.user_id, p_ator.nome, 'GUIA_' || upper(p_action), p_g.id,
            jsonb_build_object('guia', p_g.guide_number, 'de', p_from, 'para', p_to, 'status', p_status_depois, 'mov', v_id));
  return v_id;
end $$;

-- ---------------------------------------------------------------------
-- 4. Fila de sincronização: só planilha + e-mail de remessa
-- ---------------------------------------------------------------------
delete from public.sync_fila where tipo = 'email_criar';
alter table public.sync_fila drop constraint if exists sync_fila_tipo_check;
alter table public.sync_fila add constraint sync_fila_tipo_check check (tipo in ('planilha_criar', 'planilha_excluir', 'email_remessa'));

create or replace function public._sync_reservar(p_limite int default 20) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r record; v_out jsonb := '[]'::jsonb; v_com_nomes boolean := public._param('email_com_nomes', 'true') = 'true';
        v_itens jsonb; rem public.remessas%rowtype; v_mail text; v_ids bigint[]; v_linhas jsonb;
begin
  update public.sync_fila set status = 'pendente' where status = 'enviando' and atualizado_em < now() - interval '3 minutes';

  -- e-mail da remessa: 1 por remessa, ao destinatário
  for r in select f.id, f.remessa_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'email_remessa'
            order by f.id limit 10 for update skip locked loop
    select * into rem from public.remessas where id = r.remessa_id;
    select coalesce(jsonb_agg(jsonb_build_object('paciente', case when v_com_nomes then g.patient_name else null end,
             'convenio', coalesce(cv.nome, g.payer_name, g.payer_type)) order by g.id), '[]'::jsonb)
      into v_itens from public.guides g left join public.convenios cv on cv.id = g.convenio_id
     where g.remessa_id = r.remessa_id and g.excluida_em is null;
    if jsonb_array_length(v_itens) = 0 then
      update public.sync_fila set status = 'cancelado', atualizado_em = now() where id = r.id; continue;
    end if;
    select coalesce(d.email, rem.destinatario_email) into v_mail from (select 1) z left join public.destinatarios d on d.id = rem.destinatario_id;
    v_out := v_out || jsonb_build_object('ids', jsonb_build_array(r.id), 'tipo', 'email_remessa', 'dados', jsonb_build_object(
        'destinatario', rem.destinatario_nome, 'destinatarios', case when coalesce(v_mail, '') = '' then '[]'::jsonb else jsonb_build_array(v_mail) end,
        'enviado_por', rem.enviado_por_nome, 'itens', v_itens, 'url', nullif(public._param('url_sistema', ''), ''),
        'gerado_em', to_char(now() at time zone public._fuso(), 'DD/MM/YYYY HH24:MI')));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = r.id;
  end loop;

  -- planilha: inclusões em UMA chamada (lote); exclusões uma a uma
  v_ids := '{}'; v_linhas := '[]'::jsonb;
  for r in select f.id, f.guide_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'planilha_criar'
            order by f.id limit greatest(1, least(coalesce(p_limite, 20), 50)) for update skip locked loop
    if exists (select 1 from public.guides where id = r.guide_id and excluida_em is not null) then
      update public.sync_fila set status = 'cancelado', atualizado_em = now() where id = r.id; continue;
    end if;
    v_ids := v_ids || r.id;
    v_linhas := v_linhas || (select jsonb_build_object('sync_id', g.sync_id, 'numero', g.guide_number, 'paciente', g.patient_name,
               'convenio', coalesce(cv.nome, g.payer_name, g.payer_type), 'destinatario', coalesce(rm.destinatario_nome, ''),
               'enviado_por', coalesce(rm.enviado_por_nome, g.current_holder_name, ''), 'remessa', coalesce(rm.id::text, ''),
               'criada_em', to_char(g.created_at at time zone public._fuso(), 'DD/MM/YYYY HH24:MI'))
          from public.guides g left join public.convenios cv on cv.id = g.convenio_id left join public.remessas rm on rm.id = g.remessa_id
         where g.id = r.guide_id);
  end loop;
  if array_length(v_ids, 1) > 0 then
    v_out := v_out || jsonb_build_object('ids', to_jsonb(v_ids), 'tipo', 'planilha_lote', 'dados', jsonb_build_object('linhas', v_linhas));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = any (v_ids);
  end if;
  for r in select f.id, f.sync_id from public.sync_fila f where f.status = 'pendente' and f.tipo = 'planilha_excluir'
            order by f.id limit 20 for update skip locked loop
    v_out := v_out || jsonb_build_object('ids', jsonb_build_array(r.id), 'tipo', 'planilha_excluir', 'dados', jsonb_build_object('sync_id', r.sync_id));
    update public.sync_fila set status = 'enviando', tentativas = tentativas + 1, atualizado_em = now() where id = r.id;
  end loop;

  return v_out;
end $$;

-- ---------------------------------------------------------------------
-- 5. Exclusão lógica (sem a parte dos lotes do Forms)
-- ---------------------------------------------------------------------
create or replace function public.guia_excluir(p_guide_id bigint, p_pin text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare a public.perfis%rowtype := public._exigir_perfil(array['central_guias', 'gestor', 'admin']); c record; g public.guides%rowtype; v_num text;
begin
  select * into c from public._confirmar(a.user_id, p_pin, true);
  if c.erro is not null then return jsonb_build_object('ok', false, 'erro', c.erro); end if;
  g := public._travar_guia(p_guide_id);
  if g.excluida_em is not null then raise exception 'A guia já foi excluída.'; end if;
  v_num := g.guide_number;
  perform set_config('app.excluindo', 'on', true);
  -- cancela envios pendentes e pede a remoção na planilha (só o vínculo; sem nome)
  update public.sync_fila set status = 'cancelado', atualizado_em = now() where guide_id = g.id and tipo = 'planilha_criar' and status in ('pendente', 'enviando', 'erro');
  perform public._sync_enfileirar(g.id, array['planilha_excluir']);
  update public.guides set patient_name = '[excluído #' || g.id || ']', excluida_em = clock_timestamp(), excluida_por = a.user_id,
         current_status = 'concluida', closed_at = clock_timestamp(), dispatch_to_sector_id = null, dispatched_at = null,
         dispatched_by_name = null, dispatched_by_user_id = null, dispatch_is_return = false, status_antes_transito = null,
         return_to_sector_id = null, missing_since = null, cycle_custody = false, open_session_at = null, last_moved_at = clock_timestamp()
   where id = g.id;
  g.current_status := 'concluida';
  perform public._registrar_mov(g, 'close', g.current_sector_id, g.current_sector_id, null, null, null, null, a, 0, c.metodo, null, 'Guia excluída', 'concluida', a.nome);
  perform public._pos_movimento(g.id);
  perform public._auditar(a.user_id, a.nome, 'GUIA_EXCLUIDA', g.id, jsonb_build_object('guia', v_num));
  return jsonb_build_object('ok', true, 'guia', v_num);
end $$;

-- ---------------------------------------------------------------------
-- 6. Guias enviadas: busca por nome, convênio e destinatário
-- ---------------------------------------------------------------------
create or replace function public.guias_enviadas(p_filtros jsonb default '{}'::jsonb) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_q text := public._norm_nome(coalesce(p_filtros ->> 'q', '')); v_conv bigint := nullif(p_filtros ->> 'convenio_id', '')::bigint;
        v_dest bigint := nullif(p_filtros ->> 'destinatario_id', '')::bigint; v_total int; v_itens jsonb;
begin
  perform public._exigir_perfil(array['central_guias', 'gestor', 'admin']);
  select count(*) into v_total from public.guides g left join public.remessas r on r.id = g.remessa_id
   where g.excluida_em is null and (v_q = '' or g.patient_search like '%' || v_q || '%')
     and (v_conv is null or g.convenio_id = v_conv) and (v_dest is null or r.destinatario_id = v_dest);
  select coalesce(jsonb_agg(x order by x.id desc), '[]'::jsonb) into v_itens from (
    select g.id, g.guide_number as numero, g.patient_name as paciente, coalesce(cv.nome, g.payer_name, g.payer_type) as convenio,
           r.destinatario_nome as destinatario, r.enviado_por_nome as enviado_por, coalesce(r.enviado_em, g.created_at) as enviado_em, g.remessa_id
      from public.guides g left join public.remessas r on r.id = g.remessa_id left join public.convenios cv on cv.id = g.convenio_id
     where g.excluida_em is null and (v_q = '' or g.patient_search like '%' || v_q || '%')
       and (v_conv is null or g.convenio_id = v_conv) and (v_dest is null or r.destinatario_id = v_dest)
     order by g.id desc limit 200) x;
  return jsonb_build_object('total', v_total, 'itens', v_itens);
end $$;

-- ---------------------------------------------------------------------
-- 7. Parâmetros, URL do sistema, versão
-- ---------------------------------------------------------------------
delete from public.parametros where chave in ('ciclo_parado_dias', 'saldo_baixo_sessoes', 'suspeita_horas', 'transito_max_horas', 'validade_aviso_dias', 'forms_ativo', 'forms_destinatarios');
update public.parametros set valor = 'https://centraldemarcacao.github.io/controleguias/' where chave = 'url_sistema' and btrim(valor) = '';

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 11 $$;
insert into public.schema_versao (versao, arquivo) values (11, '11_enxugar.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
