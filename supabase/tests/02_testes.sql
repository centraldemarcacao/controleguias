-- Testes de regra de negócio e segurança (RLS, custódia, imutabilidade). Rodam sob o papel `authenticated`, como no Supabase.
\set ON_ERROR_STOP on
\set QUIET on
create schema if not exists t;

create or replace function t.como(p_email text, p_sql text, p_aal text default 'aal1') returns text language plpgsql as $$
declare v_res text; v_uid uuid;
begin
  select id into v_uid from auth.users where email = p_email;
  perform set_config('request.jwt.claim.sub', coalesce(v_uid::text, ''), true);
  perform set_config('request.jwt.claims', json_build_object('sub', v_uid, 'aal', p_aal)::text, true);
  execute 'set local role ' || case when p_email = 'anon' then 'anon' else 'authenticated' end;
  begin execute p_sql into v_res; exception when others then v_res := 'ERRO: ' || sqlerrm; end;
  reset role;
  return v_res;
end $$;
create or replace function t.afirma(p_nome text, p_ok boolean, p_detalhe text default '') returns void language plpgsql as $$
begin
  if p_ok then raise notice 'ok   - %', p_nome; else raise exception 'FALHOU - %  [%]', p_nome, p_detalhe; end if;
end $$;
-- chama uma RPC e devolve jsonb (levanta se vier erro)
create or replace function t.j(p_email text, p_call text) returns jsonb language plpgsql as $$
declare r text := t.como(p_email, 'select (' || p_call || ')::text');
begin
  if r like 'ERRO:%' then raise exception 'chamada falhou (% / %): %', p_email, p_call, r; end if;
  return r::jsonb;
end $$;
create or replace function t.e(p_email text, p_call text) returns text language sql as $$ select t.como(p_email, 'select (' || p_call || ')::text') $$;

insert into auth.users (email) values ('central@x'), ('fat@x'), ('recep@x'), ('recep2@x'), ('quimio@x'), ('quimio2@x'), ('gestor@x'), ('admin@x'), ('semperfil@x');
select public.admin_cadastrar_perfil('central@x', 'Carla Central', 'central_guias', 'CENTRAL', '1111');
select public.admin_cadastrar_perfil('fat@x', 'Fábio Faturamento', 'central_guias', 'FATURAMENTO', '1212');
select public.admin_cadastrar_perfil('recep@x', 'Rita Recepção', 'recepcao', 'RECEPCAO', '2222');
select public.admin_cadastrar_perfil('recep2@x', 'Rosa Recepção', 'recepcao', 'RECEPCAO', '2323');
select public.admin_cadastrar_perfil('quimio@x', 'Quirino Quimio', 'quimio', 'QUIMIO', '3333');
select public.admin_cadastrar_perfil('quimio2@x', 'Quitéria Quimio', 'quimio', 'QUIMIO', '3434');
select public.admin_cadastrar_perfil('gestor@x', 'Gil Gestor', 'gestor', null, '5555');
select public.admin_cadastrar_perfil('admin@x', 'Ada Admin', 'admin', null, '6666');

do $$
declare j jsonb; r text; g1 bigint; g2 bigint; g3 bigint; g4 bigint; i int; v_val text := (current_date + 30)::text; n int; v_notas text; v_fila jsonb; v_mov bigint; v_t1 int;
begin
  -- ============ 1. cadastro e LGPD ============
  r := t.e('recep@x', $q$public.guia_criar('Maria Souza','consultation','SUS','G-001')$q$);
  perform t.afirma('recepção não abre guia', r like 'ERRO:%Seu perfil%', r);
  r := t.e('fat@x', $q$public.guia_criar('Maria Souza','consultation','SUS','G-001')$q$);
  perform t.afirma('faturamento não abre guia (só a Central)', r like 'ERRO:%Central%', r);
  r := t.e('central@x', $q$public.guia_criar('MSA 004821','consultation','SUS','G-001')$q$);
  perform t.afirma('matrícula/iniciais rejeitadas (só nome)', r like 'ERRO:%Nome do paciente inválido%', r);
  r := t.e('central@x', $q$public.guia_criar('Jose 12345678901','consultation','SUS','G-001')$q$);
  perform t.afirma('CPF/dígitos rejeitados', r like 'ERRO:%Nome do paciente inválido%', r);
  r := t.e('central@x', $q$public.guia_criar('Maria Souza','treatment','SUS','G-001')$q$);
  perform t.afirma('tratamento exige total de sessões', r like 'ERRO:%total de sessões%', r);
  j := t.j('central@x', format($q$public.guia_criar('Jurema Brito','treatment','convenio','Q-100','Unimed',%L::date,3)$q$, v_val));
  g1 := (j -> 'guia' ->> 'id')::bigint;
  perform t.afirma('tratamento criado na Central com saldo', j -> 'guia' ->> 'current_status' = 'na_central' and j -> 'guia' ->> 'sector_code' = 'CENTRAL' and j -> 'guia' ->> 'remaining_sessions' = '3', j::text);
  perform t.afirma('guia identificada pelo nome do paciente', j -> 'guia' ->> 'patient_name' = 'Jurema Brito' and not (j -> 'guia' ? 'patient_ref'), j::text);
  perform t.afirma('código da pasta com 8 caracteres', (j -> 'guia' ->> 'folder_code') ~ '^[A-Z2-9]{8}$', j::text);
  j := t.j('central@x', $q$public.guia_criar('Carolina Silvestre','consultation','SUS','C-200')$q$);
  g2 := (j -> 'guia' ->> 'id')::bigint;
  r := t.e('central@x', $q$public.guia_criar('Carolina Silvestre','consultation','SUS','c-200')$q$);
  perform t.afirma('número duplicado (sem diferenciar caixa)', r like 'ERRO:%Já existe%', r);
  r := t.como('anon', 'select patient_name from public.guides limit 1');
  perform t.afirma('anon NÃO lê o nome do paciente', r like 'ERRO:%permission denied%', r);
  r := t.como('recep@x', 'select count(*) from information_schema.columns where table_name = ''guides'' and column_name in (''patient_ref'', ''patient_mask'')');
  perform t.afirma('colunas de matrícula/iniciais foram eliminadas', r = '0', r);
  j := t.j('central@x', $q$public.guia_criar('Sem Numero Papel','consultation','SUS')$q$);
  perform t.afirma('número do papel é opcional (código gerado pelo sistema)', j -> 'guia' ->> 'guide_number' like 'S-________', j::text);
  r := t.como('recep@x', 'select count(*) from public.guides');
  perform t.afirma('recepção lista guias', r = '3', r);
  r := t.como('semperfil@x', 'select count(*) from public.guides');
  perform t.afirma('usuário sem perfil não vê guias (RLS)', r = '0', r);
  r := t.como('anon', 'select count(*) from public.guides');
  perform t.afirma('anon sem acesso às tabelas', r like 'ERRO:%', r);
  r := t.e('anon', 'public.guias_custodia()');
  perform t.afirma('anon não executa RPC', r like 'ERRO:%permission denied%', r);
  r := t.como('central@x', 'update public.guides set current_holder_name = ''X'' where id = ' || g1);
  perform t.afirma('cliente não escreve direto na tabela', r like 'ERRO:%permission denied%', r);
  r := t.e('recep@x', 'public.guias_custodia()');
  perform t.afirma('lista mostra o nome e nenhum outro dado pessoal', r like '%Jurema Brito%' and r not like '%patient_ref%' and r not like '%cpf%', left(r, 200));

  -- ============ 2. transferência: dono único, entrega e recebimento ============
  j := t.j('central@x', format('public.guia_despachar(%s, ''QUIMIO'')', g1));
  perform t.afirma('despacho sem PIN é recusado', (j ->> 'ok') = 'false' and j ->> 'erro' like '%PIN%', j::text);
  j := t.j('central@x', format('public.guia_despachar(%s, ''QUIMIO'', ''9999'')', g1));
  perform t.afirma('PIN errado é recusado', (j ->> 'ok') = 'false' and j ->> 'erro' = 'PIN inválido.', j::text);
  r := t.e('central@x', format('public.guia_despachar(%s, ''QUIMIO'', ''1111'')', g2));
  perform t.afirma('guia de consulta não vai à Quimio (fluxo)', r like 'ERRO:%Fluxo não permitido%', r);
  j := t.j('central@x', format('public.guia_despachar(%s, ''QUIMIO'', ''1111'')', g1));
  perform t.afirma('despacho: em trânsito, dono segue sendo quem entregou', j -> 'guia' ->> 'current_status' = 'em_transito'
    and j -> 'guia' ->> 'sector_code' = 'CENTRAL' and j -> 'guia' ->> 'current_holder_name' = 'Carla Central' and j -> 'guia' ->> 'dispatch_to_code' = 'QUIMIO', j::text);
  r := t.e('recep@x', format('public.guia_despachar(%s, ''CENTRAL'', ''2222'')', g1));
  perform t.afirma('terceiro não despacha guia em trânsito', r like 'ERRO:%em trânsito%', r);
  r := t.e('recep@x', format('public.guia_receber(%s, ''2222'')', g1));
  perform t.afirma('setor errado não recebe', r like 'ERRO:%a caminho de%', r);
  r := t.e('central@x', format('public.guia_receber(%s, ''1111'')', g1));
  perform t.afirma('quem despachou não recebe', r like 'ERRO:%', r);
  j := t.j('quimio@x', format('public.guia_receber(%s, ''0000'')', g1));
  perform t.afirma('recebimento com PIN errado recusado', (j ->> 'ok') = 'false', j::text);
  j := t.j('quimio@x', format('public.guia_receber(%s, ''3333'')', g1));
  perform t.afirma('recebimento muda o dono e abre custódia de ciclo', j ->> 'acao' = 'receive' and j -> 'guia' ->> 'current_status' = 'em_tratamento'
    and j -> 'guia' ->> 'sector_code' = 'QUIMIO' and j -> 'guia' ->> 'current_holder_name' = 'Quirino Quimio' and (j -> 'guia' ->> 'cycle_custody') = 'true', j::text);
  select count(*) into n from public.guide_movements where guide_id = g1 and action = 'receive' and handed_over_by = 'Carla Central' and received_by = 'Quirino Quimio'
    and from_sector_id = (select id from public.sectors where code = 'CENTRAL') and to_sector_id = (select id from public.sectors where code = 'QUIMIO') and signature_ref like 'pin:%';
  perform t.afirma('movimentação traz entregou/recebeu/origem/destino/assinatura', n = 1, n::text);
  r := t.e('central@x', format('public.guia_despachar(%s, ''RECEPCAO'', ''1111'')', g1));
  perform t.afirma('quem não detém a guia não movimenta', r like 'ERRO:%está em Quimioterapia%', r);

  -- ============ 3. quimioterapia: custódia de ciclo, check-in e baixa ============
  r := t.e('recep@x', format('public.guia_registrar_sessao(%s)', g1));
  perform t.afirma('recepção não baixa sessão', r like 'ERRO:%Seu perfil%', r);
  j := t.j('quimio@x', format('public.guia_registrar_sessao(%s, ''checkin'')', g1));
  perform t.afirma('check-in da sessão', j -> 'guia' ->> 'open_session_at' is not null, j::text);
  r := t.e('quimio@x', format('public.guia_registrar_sessao(%s, ''checkin'')', g1));
  perform t.afirma('check-in duplicado recusado', r like 'ERRO:%já tem check-in%', r);
  r := t.e('quimio@x', format('public.guia_devolver(%s, ''CENTRAL'', ''3333'')', g1));
  perform t.afirma('não devolve com sessão aberta', r like 'ERRO:%check-in aberto%', r);
  j := t.j('quimio@x', format('public.guia_registrar_sessao(%s, ''baixa'')', g1));
  perform t.afirma('baixa debita 1 e fecha o check-in', (j ->> 'saldo') = '2' and j -> 'guia' ->> 'open_session_at' is null and j -> 'guia' ->> 'current_status' = 'em_tratamento', j::text);
  r := t.e('quimio@x', format('public.guia_registrar_sessao(%s, ''baixa'')', g1));
  perform t.afirma('duplo clique na baixa é barrado', r like 'ERRO:%menos de 10 minutos%', r);
  j := t.j('quimio@x', format('public.guia_registrar_sessao(%s, ''baixa'', null, null, true)', g1));
  perform t.afirma('baixa confirmada (forçar)', (j ->> 'saldo') = '1', j::text);
  select count(*) into n from public.guide_alerts where guide_id = g1 and kind = 'saldo_baixo' and resolved_at is null;
  perform t.afirma('alerta de saldo baixo', n = 1, n::text);
  j := t.j('quimio@x', format('public.guia_registrar_sessao(%s, ''baixa'', null, null, true)', g1));
  perform t.afirma('saldo zerado vai para aguardando_retorno', (j ->> 'saldo') = '0' and j -> 'guia' ->> 'current_status' = 'aguardando_retorno', j::text);
  select count(*) into n from public.guide_alerts where guide_id = g1 and kind = 'saldo_zerado' and resolved_at is null;
  perform t.afirma('alerta automático de saldo zerado', n = 1, n::text);
  r := t.e('quimio@x', format('public.guia_registrar_sessao(%s, ''baixa'', null, null, true)', g1));
  perform t.afirma('sem saldo não há baixa', r like 'ERRO:%', r);
  r := t.e('quimio@x', format('public.guia_despachar(%s, ''RECEPCAO'', ''3333'')', g1));
  perform t.afirma('aguardando retorno só volta ao destino de retorno', r like 'ERRO:%aguarda retorno%', r);
  j := t.j('quimio@x', format('public.guia_devolver(%s, ''CENTRAL'', ''3333'')', g1));
  perform t.afirma('devolver p/ Central: em trânsito marcado como retorno', j -> 'guia' ->> 'current_status' = 'em_transito' and (j -> 'guia' ->> 'dispatch_is_return') = 'true', j::text);
  j := t.j('central@x', format('public.guia_receber(%s, ''1111'')', g1));
  perform t.afirma('Central confirma o retorno (return_confirm)', j ->> 'acao' = 'return_confirm' and j -> 'guia' ->> 'current_status' = 'na_central', j::text);
  j := t.j('central@x', format('public.guia_fechar(%s, null, ''1111'')', g1));
  perform t.afirma('Central fecha a guia', j -> 'guia' ->> 'current_status' = 'concluida', j::text);
  select count(*) into n from public.guide_alerts where guide_id = g1 and resolved_at is null;
  perform t.afirma('alertas da guia concluída encerram sozinhos', n = 0, n::text);
  r := t.e('central@x', format('public.guia_despachar(%s, ''RECEPCAO'', ''1111'')', g1));
  perform t.afirma('guia concluída não se move', r like 'ERRO:%concluída%', r);
  select count(*), coalesce(sum(session_delta), 0) into n, v_t1 from public.guide_movements where guide_id = g1;
  perform t.afirma('cadeia do ciclo: 10 movimentações e 3 sessões', n = 10 and v_t1 = 3, n || '/' || v_t1);
  perform t.afirma('cadeia de hash da guia íntegra', (t.j('gestor@x', format('public.guia_detalhe(%s)', g1)) ->> 'cadeia_ok') = 'true');
  r := t.e('quimio@x', format('public.guia_detalhe(%s)', g1));
  perform t.afirma('linha do tempo completa sem dados do paciente', r like '%session_consume%' and r not like '%771234%', left(r, 120));

  -- ============ 4. consulta: Central → Recepção → retorno → Faturamento ============
  perform t.j('central@x', format('public.guia_despachar(%s, ''RECEPCAO'', ''1111'')', g2));
  j := t.j('recep2@x', format('public.guia_receber(%s, ''2323'')', g2));
  perform t.afirma('consulta recebida na Recepção', j -> 'guia' ->> 'current_status' = 'na_recepcao' and (j -> 'guia' ->> 'cycle_custody') = 'false', j::text);
  perform t.j('recep2@x', format('public.guia_devolver(%s, ''CENTRAL'', ''2323'', ''atendida'')', g2));
  r := t.e('recep@x', format('public.guia_receber(%s, ''2222'')', g2));
  perform t.afirma('colega da Recepção não recebe retorno destinado à Central', r like 'ERRO:%a caminho de%', r);
  j := t.j('recep2@x', format('public.guia_cancelar_despacho(%s, ''destino errado'', ''2323'')', g2));
  perform t.afirma('despacho errado é cancelado antes do recebimento', j -> 'guia' ->> 'current_status' = 'na_recepcao' and j -> 'guia' ->> 'current_holder_name' = 'Rosa Recepção', j::text);
  perform t.j('recep2@x', format('public.guia_devolver(%s, ''FATURAMENTO'', ''2323'')', g2));
  j := t.j('fat@x', format('public.guia_receber(%s, ''1212'')', g2));
  perform t.afirma('consulta chega ao Faturamento', j -> 'guia' ->> 'current_status' = 'no_faturamento' and j -> 'guia' ->> 'sector_code' = 'FATURAMENTO', j::text);
  j := t.j('fat@x', format('public.guia_fechar(%s, null, ''1212'')', g2));
  perform t.afirma('Faturamento conclui a consulta', j -> 'guia' ->> 'current_status' = 'concluida', j::text);

  -- ============ 5. extravio, localização e pendência ============
  g3 := (t.j('central@x', $q$public.guia_criar('Xavier Ximenes','consultation','particular','X-300')$q$) -> 'guia' ->> 'id')::bigint;
  perform t.j('central@x', format('public.guia_despachar(%s, ''RECEPCAO'', ''1111'')', g3));
  perform t.j('recep@x', format('public.guia_receber(%s, ''2222'')', g3));
  r := t.e('recep@x', format('public.guia_reportar(%s, ''extravio'', ''x'')', g3));
  perform t.afirma('extravio exige descrição', r like 'ERRO:%Descreva%', r);
  j := t.j('recep@x', format('public.guia_reportar(%s, ''extravio'', ''Sumiu da bancada da recepção'')', g3));
  perform t.afirma('extraviada_suspeita mantém o último responsável', j -> 'guia' ->> 'current_status' = 'extraviada_suspeita' and j -> 'guia' ->> 'current_holder_name' = 'Rita Recepção', j::text);
  r := t.e('recep@x', format('public.guia_devolver(%s, ''CENTRAL'', ''2222'')', g3));
  perform t.afirma('extraviada não se move', r like 'ERRO:%EXTRAVIADA%', r);
  select count(*) into n from public.guide_alerts where guide_id = g3 and kind = 'extraviada_suspeita' and resolved_at is null and severity = 'critico';
  perform t.afirma('alerta crítico de extravio', n = 1, n::text);
  j := t.j('recep2@x', format('public.guia_localizar(%s, ''Achada na gaveta'', ''2323'')', g3));
  perform t.afirma('localizada: quem achou vira o dono', j -> 'guia' ->> 'current_status' = 'na_recepcao' and j -> 'guia' ->> 'current_holder_name' = 'Rosa Recepção', j::text);
  select count(*) into n from public.guide_movements where guide_id = g3 and action = 'mark_found' and handed_over_by = 'Rita Recepção' and received_by = 'Rosa Recepção';
  perform t.afirma('mark_found registra último dono → quem achou', n = 1, n::text);
  perform t.j('recep@x', format('public.guia_reportar(%s, ''pendencia'', ''Falta carimbo do convênio'')', g3));
  select id into v_mov from public.guide_alerts where guide_id = g3 and kind = 'pendencia_manual' and resolved_at is null;
  perform t.afirma('pendência manual vira alerta', v_mov is not null);
  r := t.e('central@x', format('public.alerta_resolver(%s, ''ok'')', v_mov));
  perform t.afirma('resolução exige explicação', r like 'ERRO:%', r);
  j := t.j('central@x', format('public.alerta_resolver(%s, ''Carimbo providenciado'')', v_mov));
  perform t.afirma('pendência resolvida à mão', (j ->> 'ok') = 'true');

  -- ============ 6. SLA, trânsito parado, fim de turno ============
  update public.guides set last_moved_at = now() - interval '6 hours' where id = g3;
  j := public._rotina_guias();
  select count(*) into n from public.guide_alerts where guide_id = g3 and kind = 'sla_estourado' and resolved_at is null;
  perform t.afirma('SLA da Recepção (4h) estourado gera alerta', n = 1 and not exists (select 1 from public.guide_alerts where guide_id = g3 and kind = 'parada_longa' and resolved_at is null), j::text);
  update public.guides set last_moved_at = now() - interval '30 hours' where id = g3;
  perform public._sync_alertas(g3);
  select count(*) into n from public.guide_alerts where guide_id = g3 and kind = 'parada_longa' and resolved_at is null and severity = 'critico';
  perform t.afirma('parada longa fora da Central vira crítica', n = 1, n::text);
  g4 := (t.j('central@x', $q$public.guia_criar('Tadeu Silva','treatment','SUS','T-400',null,null,5)$q$) -> 'guia' ->> 'id')::bigint;
  perform t.j('central@x', format('public.guia_despachar(%s, ''QUIMIO'', ''1111'')', g4));
  update public.guides set dispatched_at = now() - interval '5 hours', last_moved_at = now() - interval '5 hours' where id = g4;
  perform public._sync_alertas(g4);
  select count(*) into n from public.guide_alerts where guide_id = g4 and kind = 'transito_parado' and resolved_at is null;
  perform t.afirma('trânsito parado alerta o DESTINO', n = 1 and (select s.code from public.guide_alerts a join public.sectors s on s.id = a.sector_id where a.guide_id = g4 and a.kind = 'transito_parado') = 'QUIMIO');
  perform t.afirma('quimio vê o alerta do próprio destino', t.e('quimio@x', 'public.alertas_listar()') like '%T-400%');
  perform t.afirma('recepção não vê alerta de outro setor', t.e('recep@x', 'public.alertas_listar()') not like '%T-400%');
  perform t.afirma('gestor vê todos os alertas', t.e('gestor@x', 'public.alertas_listar()') like '%T-400%' and t.e('gestor@x', 'public.alertas_listar()') like '%X-300%');
  update public.parametros set valor = to_char((now() at time zone 'America/Fortaleza') - interval '1 hour', 'HH24:MI') where chave = 'fim_turnos';
  update public.guides set last_moved_at = now() - interval '3 hours' where id = g3;
  perform public._sync_alertas(null);
  select count(*) into n from public.guide_alerts where guide_id = g3 and kind = 'fim_turno_sem_retorno' and resolved_at is null;
  perform t.afirma('guia fora da Central no fim do turno gera alerta', n = 1, n::text);
  perform t.afirma('quando a causa some, o alerta de SLA encerra sozinho', (select count(*) from public.guide_alerts where guide_id = g3 and kind = 'sla_estourado' and resolved_at is null) = 0);

  -- ============ 7. conciliação de fim de turno ============
  v_fila := t.j('central@x', 'public.conciliacao_fila()') -> 'itens';
  perform t.afirma('fila de conferência traz a guia parada e a em trânsito', jsonb_array_length(v_fila) = 2 and v_fila::text like '%X-300%' and v_fila::text like '%T-400%', v_fila::text);
  perform t.afirma('fila mostra último recebedor', v_fila::text like '%Rosa Recepção%');
  perform t.afirma('fila da recepção só do próprio setor', jsonb_array_length(t.j('recep@x', 'public.conciliacao_fila()') -> 'itens') = 1);
  r := t.e('central@x', format($q$public.turno_fechar('[{"guide_id":%s,"resultado":"nao_localizada"}]'::jsonb, 'fim do turno', '9999')$q$, g3));
  perform t.afirma('fechamento de turno exige PIN', r like '%PIN inválido%', r);
  j := t.j('central@x', format($q$public.turno_fechar('[{"guide_id":%s,"resultado":"nao_localizada","nota":"Procurada em toda a recepção"},{"guide_id":%s,"resultado":"localizada"}]'::jsonb, 'fim do turno da tarde', '1111')$q$, g3, g4));
  perform t.afirma('fechamento de turno concluído', (j ->> 'ok') = 'true' and (j ->> 'nao_localizadas') = '1' and (j ->> 'localizadas') = '1', j::text);
  perform t.afirma('não localizada vira extraviada_suspeita', (select current_status from public.guides where id = g3) = 'extraviada_suspeita');
  r := t.como('central@x', 'update public.turno_fechamentos set observacao = ''x''');
  perform t.afirma('cliente não altera fechamento de turno', r like 'ERRO:%', r);
  begin update public.turno_fechamentos set observacao = 'x'; r := 'permitiu'; exception when others then r := sqlerrm; end;
  perform t.afirma('fechamento de turno é imutável (até para o dono do banco)', r like 'Registro imutável%', r);
  perform t.afirma('histórico de turnos', jsonb_array_length(t.j('gestor@x', 'public.turnos_listar()')) = 1);

  -- ============ 8. imutabilidade e trilha ============
  begin update public.guide_movements set notes = 'adulterada'; r := 'permitiu'; exception when others then r := sqlerrm; end;
  perform t.afirma('UPDATE em movimentação é bloqueado', r like 'Registro imutável%', r);
  begin delete from public.guide_movements; r := 'permitiu'; exception when others then r := sqlerrm; end;
  perform t.afirma('DELETE físico de movimentação é bloqueado', r like 'Registro imutável%', r);
  begin truncate public.guide_movements cascade; r := 'permitiu'; exception when others then r := sqlerrm; end;
  perform t.afirma('TRUNCATE de movimentação é bloqueado', r like 'Registro imutável%', r);
  begin delete from public.guides where id = g1; r := 'permitiu'; exception when others then r := sqlerrm; end;
  perform t.afirma('DELETE de guia é bloqueado', r like 'Registro imutável%', r);
  begin update public.auditoria set acao = 'x'; r := 'permitiu'; exception when others then r := sqlerrm; end;
  perform t.afirma('auditoria é imutável', r like 'Registro imutável%', r);
  begin update public.guides set guide_number = 'OUTRO-1' where id = g4; r := 'permitiu'; exception when others then r := sqlerrm; end;
  perform t.afirma('número da guia é imutável', r like '%imutáveis%', r);
  begin update public.guides set current_status = 'na_central' where id = g4; r := 'permitiu'; exception when others then r := sqlerrm; end;
  perform t.afirma('constraint impede "em trânsito" incoerente (dono único)', r like '%check%', r);
  begin update public.guides set current_holder_name = '' where id = g4; r := 'permitiu'; exception when others then r := sqlerrm; end;
  perform t.afirma('guia sem responsável é impossível', r like '%check%', r);
  select id into v_mov from public.guide_movements where guide_id = g2 and action = 'receive' order by id limit 1;
  select notes into v_notas from public.guide_movements where id = v_mov;
  alter table public.guide_movements disable trigger trg_guide_movements_imutavel;
  update public.guide_movements set notes = 'adulterada' where id = v_mov;
  perform t.afirma('adulteração por fora é detectada pela cadeia de hash', (t.j('gestor@x', format('public.guia_detalhe(%s)', g2)) ->> 'cadeia_ok') = 'false');
  update public.guide_movements set notes = v_notas where id = v_mov;
  alter table public.guide_movements enable trigger trg_guide_movements_imutavel;
  perform t.afirma('cadeia volta a conferir após restauração', (t.j('gestor@x', format('public.guia_detalhe(%s)', g2)) ->> 'cadeia_ok') = 'true');
  perform t.afirma('auditoria global íntegra', (t.j('gestor@x', 'public.auditoria_verificar()') ->> 'ok') = 'true', t.e('gestor@x', 'public.auditoria_verificar()'));
  r := t.e('recep@x', 'public.auditoria_verificar()');
  perform t.afirma('recepção não verifica auditoria', r like 'ERRO:%', r);

  -- ============ 9. perfis e painel ============
  r := t.e('recep@x', 'public.painel_resumo()');
  perform t.afirma('recepção não abre o painel do gestor', r like 'ERRO:%', r);
  j := t.j('gestor@x', 'public.painel_resumo()');
  perform t.afirma('painel do gestor: indicadores', (j ->> 'extraviadas') = '1' and (j ->> 'em_transito') = '1' and (j ->> 'ativas') = '3', j::text);
  r := t.e('gestor@x', format('public.guia_despachar(%s, ''CENTRAL'', ''5555'')', g4));
  perform t.afirma('gestor acompanha, não movimenta custódia', r like 'ERRO:%Seu perfil%', r);
  perform t.afirma('função de revelar paciente foi removida (nome já é o identificador)', to_regprocedure('public.guia_revelar_paciente(bigint,text)') is null);
  j := t.j('gestor@x', 'public.painel_produtividade(current_date - 1, current_date)');
  perform t.afirma('produtividade por usuário e setor', jsonb_array_length(j -> 'por_usuario') >= 4 and jsonb_array_length(j -> 'por_setor') >= 3, left(j::text, 200));
  j := t.j('gestor@x', 'public.painel_tempo_custodia(current_date - 1, current_date)');
  perform t.afirma('tempo médio de custódia e de trânsito', jsonb_array_length(j -> 'custodia') >= 2 and jsonb_array_length(j -> 'transito') >= 1, left(j::text, 200));
  j := t.j('gestor@x', 'public.painel_gargalos(30)');
  perform t.afirma('gargalos: onde as guias travam', jsonb_array_length(j -> 'agora') = 4 and jsonb_array_length(j -> 'top_guias_paradas') >= 1, left(j::text, 200));
  perform t.afirma('custódia por pessoa', jsonb_array_length(t.j('gestor@x', 'public.painel_custodia_por_pessoa()')) >= 1);
  r := t.e('gestor@x', 'public.relatorio_movimentacoes(current_date - 1, current_date)');
  perform t.afirma('relatório de movimentações identifica só pelo nome', r like '%session_consume%' and r like '%Jurema Brito%' and r not like '%patient_ref%', left(r, 150));
  r := t.e('central@x', 'public.painel_salvar_parametro(''inatividade_min'', ''20'')');
  perform t.afirma('só admin altera parâmetros', r like 'ERRO:%', r);
  perform t.afirma('admin altera parâmetro com validação', (t.j('admin@x', 'public.painel_salvar_parametro(''inatividade_min'', ''20'')') ->> 'ok') = 'true'
    and t.e('admin@x', 'public.painel_salvar_parametro(''fim_turnos'', ''25:99'')') like 'ERRO:%');
  perform t.afirma('gestor redefine PIN e força a troca', (t.j('gestor@x', format('public.painel_definir_pin(%L, ''4545'')', (select id from auth.users where email = 'quimio2@x'))) ->> 'ok') = 'true');
  perform t.afirma('PIN trivial é recusado na troca', t.e('quimio2@x', 'public.trocar_pin(''4545'', ''1111'')') like 'ERRO:%menos óbvio%');
  perform t.afirma('troca de PIN', (t.j('quimio2@x', 'public.trocar_pin(''4545'', ''7391'')') ->> 'ok') = 'true');
  for i in 1..5 loop perform t.e('quimio2@x', 'public.trocar_pin(''0000'', ''7391'')'); end loop;
  perform t.afirma('5 PINs errados bloqueiam temporariamente', t.e('quimio2@x', 'public.trocar_pin(''7391'', ''8265'')') like '%bloqueada%');
  update public.perfis set pin_bloqueado_ate = null, pin_falhas = 0;

  -- ============ 10. lote e etiquetas ============
  select count(*) into n from public.guides;
  j := t.j('central@x', $q$public.guia_importar('[
      {"guide_number":"L-1","patient_name":"Ana Alves","guide_type":"consulta","payer_type":"SUS"},
      {"guide_number":"L-2","patient_name":"Joana 123","guide_type":"consulta","payer_type":"SUS"},
      {"guide_number":"L-1","patient_name":"Beatriz Lima","guide_type":"consulta","payer_type":"SUS"},
      {"guide_number":"L-3","patient_name":"Bruno Barros","guide_type":"quimioterapia","payer_type":"Convênio","payer_name":"Bradesco","valid_until":"31/12/2099","total_sessions":"6"}]'::jsonb, true)$q$);
  perform t.afirma('simulação de lote valida linha a linha', (j ->> 'validas') = '2' and (j ->> 'com_erro') = '2', j::text);
  perform t.afirma('simulação não grava nada', (select count(*) from public.guides) = n);
  j := t.j('central@x', $q$public.guia_importar('[{"guide_number":"L-1","patient_name":"Ana Alves","guide_type":"consulta","payer_type":"SUS"},
      {"guide_number":"L-3","patient_name":"Bruno Barros","guide_type":"tratamento","payer_type":"convenio","payer_name":"Bradesco","valid_until":"2099-12-31","total_sessions":6}]'::jsonb, false)$q$);
  perform t.afirma('importação grava e devolve códigos de pasta', (j ->> 'validas') = '2' and (select count(*) from public.guides) = n + 2 and j::text like '%folder_code%', j::text);
  j := t.j('central@x', format('public.guia_etiquetas(array[%s]::bigint[])', g4));
  perform t.afirma('etiqueta: QR só com o código da pasta', j -> 0 ->> 'qr' like 'CG:%' and j::text not like '%40004%', j::text);
  perform t.afirma('recepção não imprime etiquetas', t.e('recep@x', format('public.guia_etiquetas(array[%s]::bigint[])', g4)) like 'ERRO:%');
  j := t.j('quimio@x', format($q$public.guia_buscar('CG:%s')$q$, (select folder_code from public.guides where id = g4)));
  perform t.afirma('busca pelo QR da pasta', jsonb_array_length(j) = 1 and j -> 0 ->> 'guide_number' = 'T-400', j::text);
  perform t.afirma('busca pelo nome (sem acento/caixa), parcial e pelo número', jsonb_array_length(t.j('quimio@x', $q$public.guia_buscar('Tádeu SILVA')$q$)) = 1 and jsonb_array_length(t.j('quimio@x', $q$public.guia_buscar('tadeu')$q$)) = 1 and jsonb_array_length(t.j('quimio@x', $q$public.guia_buscar('t-400')$q$)) = 1);
  perform t.afirma('nome exato tem prioridade no ranking', (t.j('quimio@x', $q$public.guia_buscar('tadeu silva')$q$) -> 0 ->> 'rank') = '0');

  -- ============ 11. verificação em duas etapas ============
  insert into auth.mfa_factors (user_id, status) select id, 'verified' from auth.users where email = 'gestor@x';
  r := t.e('gestor@x', 'public.meu_perfil()');
  perform t.afirma('com fator verificado, sessão aal1 não opera', r like 'ERRO:%', r);
  r := t.como('gestor@x', 'select (public.meu_perfil())::text', 'aal2');
  perform t.afirma('sessão aal2 opera', r like '%"papel": "gestor"%', r);
  delete from auth.mfa_factors;

  -- ============ 12. integração por e-mail ============
  perform public.admin_definir_segredo_integracao('segredo-de-teste-com-mais-de-24-chars');
  r := t.e('anon', $q$public.integracao_fila('errado')$q$);
  perform t.afirma('integração recusa segredo errado', r like 'ERRO:%inválido%', r);
  j := t.j('anon', $q$public.integracao_verificar('segredo-de-teste-com-mais-de-24-chars')$q$);
  perform t.afirma('integração roda a rotina de alertas', j ? 'novos', j::text);
  j := t.j('anon', $q$public.integracao_fila('segredo-de-teste-com-mais-de-24-chars')$q$);
  perform t.afirma('fila de e-mails: assunto, destinatários, sem dados do paciente', jsonb_array_length(j) >= 1 and j -> 0 ->> 'assunto' like '%Controle de Guias%' and j::text not like '%771234%' and j::text not like '%90001%', left(j::text, 200));
  perform t.e('anon', format($q$public.integracao_marcar('segredo-de-teste-com-mais-de-24-chars', %s, true)$q$, j -> 0 ->> 'id'));
  perform t.afirma('e-mail marcado como enviado', (select email_status from public.guide_alerts where id = (j -> 0 ->> 'id')::bigint) = 'enviado');
  perform t.afirma('e-mails e alertas não levam nome de paciente', j::text not ilike '%jurema%' and j::text not ilike '%tadeu%' and j::text not ilike '%carolina%');

  -- ============ 13. lotes do Google Forms (destinatária externa, sem acesso ao sistema) ============
  declare v_lote jsonb; v_esp int; v_msg text; v_n2 int;
  begin
    select count(*) into v_esp from (select 1 from public.guides where patient_search in ('jurema brito', 'carolina silvestre', 'tadeu silva') and current_status <> 'concluida'
                                      group by patient_search having count(*) = 1) q;
    v_lote := public._forms_ingerir_lote('forms-resp-0001-abcdef', 'Thalita', 'envio', array['Jurema Brito', 'Carolina Silvestre', 'Tadeu Silva']);
    perform t.afirma('lote do Forms: 3 nomes para a Thalita gravados', (v_lote ->> 'ok') = 'true' and (v_lote ->> 'total') = '3' and (v_lote ->> 'duplicado') = 'false'
                     and (v_lote ->> 'destinatario') = 'Thalita', v_lote::text);
    perform t.afirma('lote vincula só quando há exatamente 1 guia ativa para o nome', (v_lote ->> 'vinculadas')::int = v_esp and v_esp >= 1
                     and (v_lote ->> 'vinculadas')::int + (v_lote ->> 'sem_guia')::int = 3, v_lote::text || ' esperado ' || v_esp);
    perform t.afirma('resposta ao Apps Script não devolve nomes', v_lote::text not ilike '%jurema%' and v_lote::text not ilike '%tadeu%');
    v_lote := public._forms_ingerir_lote('forms-resp-0001-abcdef', 'thalita', 'envio', array['Jurema Brito', 'Carolina Silvestre', 'Tadeu Silva']);
    perform t.afirma('reenvio com a mesma chave é idempotente', (v_lote ->> 'duplicado') = 'true' and (select count(*) from public.forms_lotes) = 1
                     and (select count(*) from public.forms_lote_itens) = 3, v_lote::text);
    begin perform public._forms_ingerir_lote('forms-resp-0002-abcdef', 'Maria', 'envio', array['Jurema Brito']); v_msg := 'sem erro';
    exception when others then v_msg := sqlerrm; end;
    perform t.afirma('destinatária fora da lista é recusada', v_msg like '%não autorizada%', v_msg);
    v_lote := public._forms_ingerir_lote('forms-resp-0003-abcdef', 'THALITA', 'recebimento', array['Jurema Brito', 'Jose 123', 'jurema  brito']);
    perform t.afirma('nome inválido ou repetido é rejeitado por posição; o resto grava', (v_lote ->> 'gravados') = '1' and jsonb_array_length(v_lote -> 'rejeitados_posicoes') = 2
                     and v_lote::text not ilike '%jose%', v_lote::text);
    begin perform public._forms_ingerir_lote('forms-resp-0004-abcdef', 'Thalita', 'envio', array['123', '']); v_msg := 'sem erro';
    exception when others then v_msg := sqlerrm; end;
    perform t.afirma('lote sem nenhum nome válido não é gravado', v_msg like '%Nenhum nome válido%' and not exists (select 1 from public.forms_lotes where chave = 'forms-resp-0004-abcdef'), v_msg);
    r := t.e('anon', $q$public._forms_ingerir_lote('forms-resp-0005-abcdef','Thalita','envio',array['Ana Alves'])$q$);
    perform t.afirma('anon não executa a ingestão', r like 'ERRO:%permission denied%', r);
    r := t.e('central@x', $q$public._forms_ingerir_lote('forms-resp-0005-abcdef','Thalita','envio',array['Ana Alves'])$q$);
    perform t.afirma('usuário autenticado também não (só service_role)', r like 'ERRO:%permission denied%', r);
    r := t.como('central@x', 'select count(*) from public.forms_lotes');
    perform t.afirma('cliente não lê tabelas de lote direto', r like 'ERRO:%permission denied%', r);
    r := t.como('anon', 'select count(*) from public.forms_lote_itens');
    perform t.afirma('anon não lê itens de lote', r like 'ERRO:%permission denied%', r);
    r := t.e('recep@x', 'public.lotes_listar()');
    perform t.afirma('recepção não vê lotes', r like 'ERRO:%Seu perfil%', r);
    j := t.j('central@x', 'public.lotes_listar()');
    perform t.afirma('Central vê lotes com o vínculo da guia', jsonb_array_length(j) = 2 and j::text like '%Thalita%' and j::text like '%Jurema Brito%', left(j::text, 300));
    perform t.afirma('auditoria dos lotes não contém nomes', not exists (select 1 from public.auditoria where acao in ('LOTE_FORMS', 'GUIA_LOTE_FORMS') and detalhes::text ~* 'jurema|carolina|tadeu')
                     and exists (select 1 from public.auditoria where acao = 'LOTE_FORMS'));
    begin update public.forms_lotes set destinatario = 'Outra'; v_msg := 'sem erro'; exception when others then v_msg := sqlerrm; end;
    perform t.afirma('lotes são imutáveis', v_msg like '%imutável%', v_msg);
    update public.parametros set valor = 'false' where chave = 'forms_ativo';
    begin perform public._forms_ingerir_lote('forms-resp-0006-abcdef', 'Thalita', 'envio', array['Ana Alves']); v_msg := 'sem erro'; exception when others then v_msg := sqlerrm; end;
    update public.parametros set valor = 'true' where chave = 'forms_ativo';
    perform t.afirma('integração pode ser desligada (forms_ativo)', v_msg like '%desativada%', v_msg);
  end;

  -- ============ 14. convênios, cadastro enxuto, exclusão lógica, sincronização, acessos ============
  declare v_conv bigint; v_conv2 bigint; v_gid bigint; v_gid2 bigint; v_msg2 text; v_lote_item text; v_res jsonb;
  begin
    j := t.j('central@x', 'public.convenios_listar(true)');
    perform t.afirma('SUS e Particular já vêm cadastrados', j::text like '%"SUS"%' and j::text like '%"Particular"%', j::text);
    j := t.j('central@x', $q$public.convenio_salvar(null, 'Unimed Teste')$q$);
    v_conv := (j -> 'convenio' ->> 'id')::bigint;
    perform t.afirma('cria convênio', (j ->> 'ok') = 'true', j::text);
    r := t.e('central@x', $q$public.convenio_salvar(null, 'unimed  teste')$q$);
    perform t.afirma('convênio duplicado (sem acento/caixa) é recusado', r like 'ERRO:%Já existe%', r);
    r := t.e('recep@x', $q$public.convenio_salvar(null, 'Outro')$q$);
    perform t.afirma('recepção não gerencia convênios', r like 'ERRO:%Seu perfil%', r);
    j := t.j('recep@x', 'public.convenios_listar(true)');
    perform t.afirma('qualquer perfil lista convênios ativos', j::text like '%Unimed Teste%');
    j := t.j('central@x', format('public.convenio_salvar(%s, ''Unimed Nacional'', false)', v_conv));
    perform t.afirma('edita e desativa convênio', (j -> 'convenio' ->> 'ativo') = 'false' and (j -> 'convenio' ->> 'nome') = 'Unimed Nacional', j::text);
    r := t.e('central@x', format('public.guia_registrar(%L, %s)', 'Paula Prado', v_conv));
    perform t.afirma('convênio desativado não aceita guia nova', r like 'ERRO:%desativado%', r);
    perform t.j('central@x', format('public.convenio_salvar(%s, ''Unimed Nacional'', true)', v_conv));

    -- cadastro enxuto: nome + convênio + localização
    j := t.j('central@x', format('public.guia_registrar(%L, %s, ''RECEPCAO'')', 'Paula Prado', v_conv));
    v_gid := (j -> 'guia' ->> 'id')::bigint;
    perform t.afirma('guia enxuta nasce na localização escolhida', (j ->> 'ok') = 'true' and (j -> 'guia' ->> 'sector_code') = 'RECEPCAO'
                     and (j -> 'guia' ->> 'current_status') = 'na_recepcao' and (j -> 'guia' ->> 'guide_number') like 'S-%', j::text);
    perform t.afirma('convênio fica vinculado à guia', (select payer_type from public.guides where id = v_gid) = 'convenio'
                     and (select convenio_id from public.guides where id = v_gid) = v_conv);
    r := t.e('central@x', $q$public.guia_registrar('Paula 123', 1)$q$);
    perform t.afirma('nome com número continua inválido', r like 'ERRO:%Nome do paciente inválido%', r);
    r := t.e('central@x', format('public.guia_registrar(%L, %s, ''MARTE'')', 'Teresa Tavares', v_conv));
    perform t.afirma('localização inválida é recusada', r like 'ERRO:%Localização inválida%', r);
    r := t.e('recep@x', format('public.guia_registrar(%L, %s)', 'Teresa Tavares', v_conv));
    perform t.afirma('só a Central registra guia', r like 'ERRO:%Seu perfil%', r);
    j := t.j('recep@x', format('public.guias_custodia(%L::jsonb)', '{"q":"paula"}'));
    perform t.afirma('Recepção localiza a guia pelo nome', j::text like '%Paula Prado%' and j::text like '%Unimed Nacional%', left(j::text, 200));
    perform t.afirma('guia criada enfileira planilha e e-mail (sem nome na fila)',
      (select count(*) from public.sync_fila where guide_id = v_gid and status = 'pendente') = 2
      and not exists (select 1 from public.sync_fila f where f::text ilike '%paula%'));

    -- reservar jobs: planilha com nome, e-mail para a Recepção
    v_res := public._sync_reservar(20);
    perform t.afirma('reserva monta payload da planilha com o vínculo', v_res::text like '%"planilha_lote"%' and v_res::text like '%Paula Prado%' and v_res::text like '%' || (select sync_id::text from public.guides where id = v_gid) || '%', left(v_res::text, 300));
    perform t.afirma('e-mail vai para o setor da localização', v_res::text like '%"email_criar"%' and v_res::text like '%recep@x%' and v_res::text not like '%central@x%', left(v_res::text, 400));
    perform public._sync_marcar((select array_agg(id) from public.sync_fila where guide_id = v_gid and tipo = 'planilha_criar'), true);
    perform public._sync_marcar((select array_agg(id) from public.sync_fila where guide_id = v_gid and tipo = 'email_criar'), false, 'Brevo 401');
    j := t.j('central@x', 'public.sync_status()');
    perform t.afirma('status mostra o erro para reprocessar', (j ->> 'com_erro') = '1' and j::text like '%Brevo 401%' and j::text not like '%Paula%', j::text);
    j := t.j('central@x', 'public.sync_reprocessar()');
    perform t.afirma('reprocessar recoloca na fila', (j ->> 'reenfileirados') = '1', j::text);
    r := t.e('recep@x', 'public.sync_status()');
    perform t.afirma('recepção não vê a fila de sincronização', r like 'ERRO:%Seu perfil%', r);
    update public.parametros set valor = 'false' where chave = 'email_com_nomes';
    v_res := public._sync_reservar(20);
    update public.parametros set valor = 'true' where chave = 'email_com_nomes';
    perform t.afirma('email_com_nomes=false tira o nome do e-mail', v_res::text like '%"email_criar"%' and v_res::text not like '%Paula%', left(v_res::text, 300));

    -- exclusão lógica
    r := t.e('recep@x', format('public.guia_excluir(%s, ''2222'')', v_gid));
    perform t.afirma('recepção não exclui guia', r like 'ERRO:%Seu perfil%', r);
    j := t.j('central@x', format('public.guia_excluir(%s, ''0000'')', v_gid));
    perform t.afirma('exclusão exige PIN correto', (j ->> 'ok') = 'false', j::text);
    j := t.j('central@x', format('public.guia_excluir(%s, ''1111'')', v_gid));
    perform t.afirma('exclui a guia', (j ->> 'ok') = 'true', j::text);
    perform t.afirma('nome apagado do banco', (select patient_name from public.guides where id = v_gid) = '[excluído #' || v_gid || ']'
                     and not exists (select 1 from public.guides where patient_search like '%paula%'));
    j := t.j('central@x', format('public.guias_custodia(%L::jsonb)', '{"q":"paula"}'));
    perform t.afirma('guia excluída some das buscas', j::text not like '%Paula%' and j::text not like '%excluído%', left(j::text, 200));
    perform t.afirma('exclusão enfileira remoção da planilha', exists (select 1 from public.sync_fila where guide_id = v_gid and tipo = 'planilha_excluir' and status = 'pendente'));
    perform t.afirma('e-mail pendente da guia excluída é cancelado', not exists (select 1 from public.sync_fila where guide_id = v_gid and tipo = 'email_criar' and status in ('pendente', 'enviando')));
    v_res := public._sync_reservar(20);
    perform t.afirma('payload da exclusão só leva o vínculo', v_res::text like '%planilha_excluir%' and v_res::text not like '%Paula%', left(v_res::text, 300));
    perform t.afirma('auditoria da exclusão sem nome', exists (select 1 from public.auditoria where acao = 'GUIA_EXCLUIDA') and not exists (select 1 from public.auditoria where detalhes::text ilike '%paula%'));
    r := t.e('central@x', format('public.guia_excluir(%s, ''1111'')', v_gid));
    perform t.afirma('não exclui duas vezes', r like 'ERRO:%já foi excluída%', r);
    begin update public.guides set patient_name = 'Volta Atras' where id = v_gid; v_msg2 := 'sem erro'; exception when others then v_msg2 := sqlerrm; end;
    perform t.afirma('guia excluída é imutável', v_msg2 like '%excluída%', v_msg2);
    -- nome copiado em lote do Forms também é apagado
    perform public._forms_ingerir_lote('forms-resp-9001-abcdef', 'Thalita', 'envio', array['Carolina Silvestre']);
    j := t.j('central@x', format('public.guia_registrar(%L, 1, ''CENTRAL'')', 'Dalva Dias'));
    v_gid2 := (j -> 'guia' ->> 'id')::bigint;
    perform public._forms_ingerir_lote('forms-resp-9002-abcdef', 'Thalita', 'envio', array['Dalva Dias']);
    perform t.afirma('lote vinculou a guia nova', exists (select 1 from public.forms_lote_itens where guide_id = v_gid2));
    perform t.j('central@x', format('public.guia_excluir(%s, ''1111'')', v_gid2));
    perform t.afirma('exclusão apaga o nome também nos lotes do Forms', not exists (select 1 from public.forms_lote_itens where patient_search like '%dalva%')
                     and exists (select 1 from public.forms_lote_itens where guide_id = v_gid2 and patient_name like '[excluído%'));
    begin delete from public.forms_lote_itens where guide_id = v_gid2; v_msg2 := 'sem erro'; exception when others then v_msg2 := sqlerrm; end;
    perform t.afirma('itens de lote continuam sem DELETE', v_msg2 like '%imutável%', v_msg2);

    -- exclusão de convênio
    r := t.e('central@x', format('public.convenio_excluir(%s)', v_conv));
    perform t.afirma('convênio em uso não é excluído', r like 'ERRO:%guia(s) vinculada(s)%', r);
    r := t.e('central@x', 'public.convenio_excluir(1)');
    perform t.afirma('convênio padrão não é excluído', r like 'ERRO:%padrão%', r);
    j := t.j('central@x', $q$public.convenio_salvar(null, 'Convênio Vazio')$q$);
    v_conv2 := (j -> 'convenio' ->> 'id')::bigint;
    j := t.j('central@x', format('public.convenio_excluir(%s)', v_conv2));
    perform t.afirma('convênio sem uso é excluído', (j ->> 'ok') = 'true', j::text);

    -- gestão de acessos (só o dono = perfil mais antigo)
    j := t.j('central@x', 'public.acessos_listar()');
    perform t.afirma('dono lista os acessos', jsonb_array_length(j) >= 8, left(j::text, 200));
    r := t.e('gestor@x', 'public.acessos_listar()');
    perform t.afirma('gestor não gerencia acessos', r like 'ERRO:%proprietário%', r);
    r := t.e('recep@x', $q$public.acesso_salvar('recep@x', 'X', 'admin', null, '7391')$q$);
    perform t.afirma('recepção não se promove', r like 'ERRO:%proprietário%', r);
    j := t.j('central@x', $q$public.acesso_ativar('recep2@x', false)$q$);
    perform t.afirma('dono desativa um acesso', (j ->> 'ok') = 'true' and (select not ativo from public.perfis where email = 'recep2@x'));
    perform t.j('central@x', $q$public.acesso_ativar('recep2@x', true)$q$);
    r := t.e('central@x', $q$public.acesso_ativar('central@x', false)$q$);
    perform t.afirma('dono não desativa a si mesmo', r like 'ERRO:%próprio acesso%', r);
    perform t.afirma('anon não executa nada novo', t.como('anon', 'select public.sync_status()') like 'ERRO:%permission denied%'
                     and t.como('anon', 'select public._sync_reservar(1)') like 'ERRO:%permission denied%');
    r := t.como('central@x', 'select public._sync_reservar(1)');
    perform t.afirma('reserva da fila é só do service_role', r like 'ERRO:%permission denied%', r);
    r := t.como('central@x', 'select count(*) from public.sync_fila');
    perform t.afirma('cliente não lê a fila direto', r like 'ERRO:%permission denied%', r);
  end;

  -- 15. REMESSAS: destinatários, envio em lote (cada paciente com o seu convênio), e-mail, planilha, etiquetas
  declare v_dest bigint; v_sus bigint; v_part bigint; v_rem bigint; v_conv2 bigint; v_gid bigint; v_res jsonb;
  begin
    select id into v_sus from public.convenios where nome_norm = 'sus';
    select id into v_part from public.convenios where nome_norm = 'particular';
    select id into v_conv2 from public.convenios where nome_norm = 'unimed nacional';
    update public.sync_fila set status = 'cancelado' where status in ('pendente', 'enviando', 'erro');
    r := t.e('recep@x', $q$public.destinatario_salvar(null, 'Thalita', 'thalita@exemplo.org')$q$);
    perform t.afirma('recepção não cadastra destinatário', r like 'ERRO:%Seu perfil%', r);
    r := t.e('central@x', $q$public.destinatario_salvar(null, 'Thalita', 'sem-arroba')$q$);
    perform t.afirma('e-mail inválido é recusado', r like 'ERRO:%e-mail válido%', r);
    j := t.j('central@x', $q$public.destinatario_salvar(null, 'Thalita Lima', 'Thalita@Exemplo.org')$q$);
    v_dest := (j -> 'destinatario' ->> 'id')::bigint;
    perform t.afirma('cria destinatário (e-mail normalizado)', (j ->> 'ok') = 'true' and (j -> 'destinatario' ->> 'email') = 'thalita@exemplo.org', j::text);
    r := t.e('central@x', $q$public.destinatario_salvar(null, 'thalita  lima', 'outro@exemplo.org')$q$);
    perform t.afirma('destinatário duplicado é recusado', r like 'ERRO:%Já existe%', r);

    r := t.e('recep@x', format('public.remessa_enviar(%s, %L::jsonb)', v_dest, '[{"nome":"Ana Souza","convenio_id":' || v_sus || '}]'));
    perform t.afirma('só a Central envia remessa', r like 'ERRO:%Seu perfil%', r);
    r := t.e('central@x', format('public.remessa_enviar(%s, %L::jsonb)', v_dest, '[]'));
    perform t.afirma('remessa vazia é recusada', r like 'ERRO:%pelo menos um paciente%', r);
    r := t.e('central@x', format('public.remessa_enviar(%s, %L::jsonb)', v_dest, '[{"nome":"Ana Souza","convenio_id":null}]'));
    perform t.afirma('cada paciente precisa de convênio', r like 'ERRO:%Escolha o convênio de "Ana Souza"%', r);
    r := t.e('central@x', format('public.remessa_enviar(%s, %L::jsonb)', v_dest, '[{"nome":"Ana Souza","convenio_id":' || v_sus || '},{"nome":"Rua 12345","convenio_id":' || v_sus || '}]'));
    perform t.afirma('nome inválido recusa a remessa inteira', r like 'ERRO:%' and not exists (select 1 from public.guides where patient_name = 'Ana Souza'), r);
    perform t.afirma('remessa recusada não grava nada', (select count(*) from public.remessas) = 0);

    j := t.j('central@x', format('public.remessa_enviar(%s, %L::jsonb)', v_dest,
         '[{"nome":"Jurema Brito","convenio_id":' || v_sus || '},{"nome":"Carolina Silvestre","convenio_id":' || v_conv2 || '},{"nome":"Tadeu Silva","convenio_id":' || v_part || '}]'));
    v_rem := (j -> 'remessa' ->> 'id')::bigint;
    perform t.afirma('envia a remessa com 3 pacientes', (j ->> 'ok') = 'true' and jsonb_array_length(j -> 'itens') = 3 and (j -> 'remessa' ->> 'destinatario') = 'Thalita Lima', left(j::text, 300));
    perform t.afirma('cada guia tem o seu convênio', (select count(distinct convenio_id) from public.guides where remessa_id = v_rem) = 3);
    perform t.afirma('devolve o remetente para a etiqueta', (j -> 'remessa' ->> 'enviado_por') is not null and length(j -> 'remessa' ->> 'enviado_por') > 1);
    perform t.afirma('fila: 1 e-mail + 3 linhas de planilha, sem nome',
      (select count(*) from public.sync_fila where remessa_id = v_rem and tipo = 'email_remessa' and status = 'pendente') = 1
      and (select count(*) from public.sync_fila f join public.guides g on g.id = f.guide_id where g.remessa_id = v_rem and f.tipo = 'planilha_criar') = 3
      and not exists (select 1 from public.sync_fila f where f::text ilike '%jurema%'));
    v_res := public._sync_reservar(20);
    perform t.afirma('e-mail vai ao destinatário, com nomes e convênios',
      v_res::text like '%"email_remessa"%' and v_res::text like '%thalita@exemplo.org%' and v_res::text like '%Jurema Brito%' and v_res::text like '%Carolina Silvestre%'
      and v_res::text like '%Tadeu Silva%' and v_res::text like '%Unimed Nacional%' and v_res::text like '%"enviado_por"%', left(v_res::text, 500));
    perform t.afirma('e-mail é o primeiro job (envio rápido)', (v_res::jsonb -> 0 ->> 'tipo') = 'email_remessa');
    perform t.afirma('planilha em um único lote com destinatário e remetente',
      v_res::text like '%"planilha_lote"%' and (select count(*) from jsonb_array_elements(v_res::jsonb) x where x ->> 'tipo' = 'planilha_lote') = 1
      and v_res::text like '%"destinatario": "Thalita Lima"%' and v_res::text like '%"remessa": "' || v_rem || '"%', left(v_res::text, 500));
    perform t.afirma('e-mail da remessa não vai ao setor', v_res::text not like '%recep@x%');
    perform public._sync_marcar((select array_agg(id) from public.sync_fila where remessa_id = v_rem), true);
    perform public._sync_marcar((select array_agg(f.id) from public.sync_fila f join public.guides g on g.id = f.guide_id where g.remessa_id = v_rem), true);
    j := t.j('central@x', 'public.sync_status()');
    perform t.afirma('status lista o e-mail da remessa pelo destinatário', j::text like '%Thalita Lima%' and j::text not like '%Jurema%', left(j::text, 300));

    j := t.j('central@x', 'public.remessas_recentes()');
    perform t.afirma('histórico traz os itens para reimprimir etiquetas', jsonb_array_length(j -> 0 -> 'itens') = 3 and (j -> 0 ->> 'destinatario') = 'Thalita Lima', left(j::text, 300));
    r := t.e('recep@x', 'public.remessas_recentes()');
    perform t.afirma('recepção não vê remessas', r like 'ERRO:%Seu perfil%', r);
    j := t.j('central@x', format('public.guias_custodia(%L::jsonb)', '{"q":"tadeu"}'));
    perform t.afirma('guia da remessa é localizável pelo nome', j::text like '%Tadeu Silva%' and j::text like '%Particular%', left(j::text, 200));

    -- excluir uma guia da remessa: some do histórico e do e-mail pendente de reenvio
    j := t.j('central@x', 'public.remessas_recentes()');
    v_gid := (j -> 0 -> 'itens' -> 0 ->> 'guide_id')::bigint;
    j := t.j('central@x', format('public.guia_excluir(%s, ''1111'')', v_gid));
    perform t.afirma('exclui guia de uma remessa', (j ->> 'ok') = 'true', j::text);
    j := t.j('central@x', 'public.remessas_recentes()');
    perform t.afirma('guia excluída sai do histórico (nome apagado)', jsonb_array_length(j -> 0 -> 'itens') = 2 and j::text not like '%excluído%', left(j::text, 300));
    perform public.sync_reprocessar();
    update public.sync_fila set status = 'pendente' where remessa_id = v_rem;
    v_res := public._sync_reservar(20);
    perform t.afirma('reenvio do e-mail não inclui a guia excluída', v_res::text like '%"email_remessa"%' and v_res::text not like '%Jurema%' and v_res::text like '%Tadeu%', left(v_res::text, 400));

    -- destinatário: desativar, excluir
    j := t.j('central@x', format('public.destinatario_salvar(%s, %L, %L, false)', v_dest, 'Thalita Lima', 'thalita@exemplo.org'));
    r := t.e('central@x', format('public.remessa_enviar(%s, %L::jsonb)', v_dest, '[{"nome":"Ana Souza","convenio_id":' || v_sus || '}]'));
    perform t.afirma('destinatário desativado não recebe remessa', r like 'ERRO:%desativado%', r);
    r := t.e('central@x', format('public.destinatario_excluir(%s)', v_dest));
    perform t.afirma('destinatário com remessa só se desativa', r like 'ERRO:%Desative%', r);
    j := t.j('central@x', $q$public.destinatario_salvar(null, 'Provisório', 'prov@exemplo.org')$q$);
    j := t.j('central@x', format('public.destinatario_excluir(%s)', (j -> 'destinatario' ->> 'id')));
    perform t.afirma('destinatário sem remessa é excluído', (j ->> 'ok') = 'true', j::text);
    perform t.afirma('auditoria da remessa sem nomes', exists (select 1 from public.auditoria where acao = 'REMESSA_ENVIADA')
                     and not exists (select 1 from public.auditoria where acao in ('REMESSA_ENVIADA', 'DESTINATARIO_CRIADO') and detalhes::text ilike '%jurema%'));
    r := t.como('central@x', 'select count(*) from public.remessas');
    perform t.afirma('cliente não lê remessas nem destinatários direto', r like 'ERRO:%permission denied%'
                     and t.como('central@x', 'select count(*) from public.destinatarios') like 'ERRO:%permission denied%');
    perform t.afirma('anon não usa remessas', t.como('anon', 'select public.remessa_enviar(1, ''[]''::jsonb)') like 'ERRO:%permission denied%');
  end;

  perform t.afirma('instalação na versão esperada', public.versao_schema() = public._versao_esperada());
  raise notice 'TODOS OS TESTES PASSARAM';
end $$;
