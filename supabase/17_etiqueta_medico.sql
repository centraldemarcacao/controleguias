-- =====================================================================
-- 17 — Guia com médico(a) e data do atendimento (ambos opcionais), usados na etiqueta.
-- =====================================================================
alter table public.guides add column if not exists medico text;
alter table public.guides add column if not exists data_atendimento date;
do $mig$ begin
  if not exists (select 1 from pg_constraint where conname = 'guides_medico_tam') then
    alter table public.guides add constraint guides_medico_tam check (medico is null or length(medico) between 2 and 80);
  end if;
end $mig$;

do $mig$
declare x jsonb; def text;
begin
  for x in select * from jsonb_array_elements(jsonb_build_array(
    jsonb_build_object('f', 'public.remessa_enviar(bigint,jsonb,text)',
      'a', $a$'tipo', public._tipo_guia(it ->> 'tipo'));$a$,
      'n', $a$'tipo', public._tipo_guia(it ->> 'tipo'),
        'medico', nullif(public._titulo_ptbr(left(btrim(coalesce(it ->> 'medico', '')), 80)), ''),
        'data_atendimento', case when coalesce(it ->> 'data_atendimento', '') ~ '^\d{4}-\d{2}-\d{2}$' then it ->> 'data_atendimento' else null end);$a$),
    jsonb_build_object('f', 'public.remessa_enviar(bigint,jsonb,text)',
      'a', $a$remessa_id, total_sessions,$a$, 'n', $a$remessa_id, medico, data_atendimento, total_sessions,$a$),
    jsonb_build_object('f', 'public.remessa_enviar(bigint,jsonb,text)',
      'a', $a$v.id, rem.id, 0,$a$, 'n', $a$v.id, rem.id, nullif(it ->> 'medico', ''), nullif(it ->> 'data_atendimento', '')::date, 0,$a$),
    jsonb_build_object('f', 'public.remessa_enviar(bigint,jsonb,text)',
      'a', $a$'convenio', v.nome, 'tipo', case g.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end);$a$,
      'n', $a$'convenio', v.nome, 'tipo', case g.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end, 'medico', g.medico, 'data_atendimento', g.data_atendimento);$a$),
    jsonb_build_object('f', 'public.remessas_recentes(integer)',
      'a', $a$'tipo', case g.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end) order by g.id)$a$,
      'n', $a$'tipo', case g.guide_type when 'treatment' then 'Quimioterapia' else 'Consulta' end, 'medico', g.medico, 'data_atendimento', g.data_atendimento) order by g.id)$a$)
  )) loop
    def := pg_get_functiondef((x ->> 'f')::regprocedure);
    if position((x ->> 'n') in def) > 0 then continue; end if;
    if position((x ->> 'a') in def) = 0 then raise exception 'Trecho não encontrado em %: %', x ->> 'f', x ->> 'a'; end if;
    execute replace(def, x ->> 'a', x ->> 'n');
  end loop;
end $mig$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 17 $$;
insert into public.schema_versao (versao, arquivo) values (17, '17_etiqueta_medico.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
