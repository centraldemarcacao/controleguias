-- Verificação pós-instalação (somente leitura). Cole no SQL Editor do Supabase: toda linha deve começar com "ok".
select case when public.versao_schema() = public._versao_esperada() then 'ok   - schema na versão ' || public.versao_schema()
            else 'FALHOU - versão instalada ' || public.versao_schema() || ', esperada ' || public._versao_esperada() || ' (faltou rodar alguma migração)' end as resultado
union all select case when (select count(*) from public.sectors where code in ('CENTRAL','RECEPCAO','QUIMIO','FATURAMENTO')) = 4 then 'ok   - 4 setores' else 'FALHOU - setores' end
union all select case when (select count(*) from pg_tables where schemaname = 'public' and tablename in
        ('sectors','guides','guide_movements','perfis','parametros','auditoria','convenios','sync_fila','destinatarios','remessas') and rowsecurity) = 10
        then 'ok   - RLS ligado nas 10 tabelas' else 'FALHOU - alguma tabela está sem RLS' end
union all select case when not has_table_privilege('anon', 'public.guides', 'select') and not has_column_privilege('authenticated', 'public.guides', 'patient_search', 'update') and not has_table_privilege('authenticated', 'public.remessas', 'select') and not has_table_privilege('anon', 'public.destinatarios', 'select') then 'ok   - nomes de pacientes: anon sem acesso; remessas só por RPC' else 'FALHOU - nomes legíveis por anon ou remessas expostas' end
union all select case when not has_column_privilege('authenticated', 'public.perfis', 'pin_hash', 'select') then 'ok   - pin_hash ilegível para o cliente' else 'FALHOU - pin_hash legível' end
union all select case when not has_table_privilege('authenticated', 'public.guide_movements', 'delete') and not has_table_privilege('authenticated', 'public.guide_movements', 'insert')
        and not has_table_privilege('authenticated', 'public.guides', 'update') then 'ok   - cliente sem INSERT/UPDATE/DELETE direto' else 'FALHOU - cliente escreve direto' end
union all select case when (select count(*) from pg_trigger where tgname in ('trg_guide_movements_imutavel','trg_guide_movements_sem_truncate','trg_auditoria_imutavel','trg_guides_sem_delete','trg_mov_hash') and not tgisinternal) = 5
        then 'ok   - triggers de imutabilidade e hash ativos' else 'FALHOU - falta trigger de imutabilidade' end
union all select case when not has_function_privilege('anon', 'public.remessa_enviar(bigint,jsonb,text)', 'execute') and has_function_privilege('authenticated', 'public.remessa_enviar(bigint,jsonb,text)', 'execute')
        then 'ok   - RPCs só para autenticados' else 'FALHOU - permissão de RPC' end
union all select case when not has_function_privilege('authenticated', 'public._auditar(uuid,text,text,bigint,jsonb)', 'execute') then 'ok   - funções internas (_) fechadas ao cliente' else 'FALHOU - função interna exposta' end
union all select case when (select count(*) from public.perfis where ativo) >= 1 then 'ok   - há perfis ativos (' || (select count(*) from public.perfis where ativo) || ')' else 'FALHOU - nenhum perfil: rode admin_cadastrar_perfil' end
union all select case when ((public._auditoria_conferir() ->> 'ok') = 'true') then 'ok   - cadeia de auditoria íntegra' else 'FALHOU - cadeia de auditoria quebrada' end
union all select case when not has_table_privilege('anon','public.sync_fila','select') and not has_table_privilege('authenticated','public.sync_fila','select') and not has_function_privilege('authenticated','public._sync_reservar(int)','execute') and has_function_privilege('service_role','public._sync_reservar(int)','execute') then 'ok   - fila de sincronização só pelo service_role' else 'FALHOU - permissões da fila de sincronização' end;
