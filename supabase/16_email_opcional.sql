-- =====================================================================
-- 16 — E-mail do destinatário passa a ser OPCIONAL.
-- Sem e-mail: a remessa é registrada normalmente e a planilha é atualizada; só o e-mail ao destinatário deixa de ser enviado
-- (o job de e-mail é cancelado, sem acusar erro na Sincronização).
-- =====================================================================
alter table public.destinatarios alter column email drop not null;
do $mig$
declare c record;
begin
  for c in select conname from pg_constraint where conrelid = 'public.destinatarios'::regclass and contype = 'c' and pg_get_constraintdef(oid) ilike '%email%' loop
    execute format('alter table public.destinatarios drop constraint %I', c.conname);
  end loop;
  alter table public.destinatarios add constraint destinatarios_email_check
    check (email is null or (length(email) <= 120 and email ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'));
end $mig$;

do $mig$
declare x jsonb; def text;
begin
  for x in select * from jsonb_array_elements(jsonb_build_array(
    jsonb_build_object('f', 'public.destinatario_salvar(bigint,text,text,boolean)',
      'a', $a$if v_mail !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' or length(v_mail) > 120 then raise exception 'Informe um e-mail válido para o destinatário.'; end if;$a$,
      'n', $a$if v_mail <> '' and (v_mail !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' or length(v_mail) > 120) then raise exception 'Informe um e-mail válido ou deixe o campo em branco.'; end if;$a$),
    jsonb_build_object('f', 'public.destinatario_salvar(bigint,text,text,boolean)', 'a', $a$values (v_nome, v_mail,$a$, 'n', $a$values (v_nome, nullif(v_mail, ''),$a$),
    jsonb_build_object('f', 'public.destinatario_salvar(bigint,text,text,boolean)', 'a', $a$email = v_mail,$a$, 'n', $a$email = nullif(v_mail, ''),$a$),
    jsonb_build_object('f', 'public._sync_reservar(integer)',
      'a', $a$select coalesce(d.email, rem.destinatario_email) into v_mail from (select 1) z left join public.destinatarios d on d.id = rem.destinatario_id;$a$,
      'n', $a$select coalesce(d.email, rem.destinatario_email) into v_mail from (select 1) z left join public.destinatarios d on d.id = rem.destinatario_id;
    if coalesce(v_mail, '') = '' then   -- destinatário sem e-mail: nada a enviar (não é erro)
      update public.sync_fila set status = 'cancelado', atualizado_em = now() where id = r.id; continue;
    end if;$a$)
  )) loop
    def := pg_get_functiondef((x ->> 'f')::regprocedure);
    if position((x ->> 'n') in def) > 0 then continue; end if;
    if position((x ->> 'a') in def) = 0 then raise exception 'Trecho não encontrado em %: %', x ->> 'f', x ->> 'a'; end if;
    execute replace(def, x ->> 'a', x ->> 'n');
  end loop;
end $mig$;

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 16 $$;
insert into public.schema_versao (versao, arquivo) values (16, '16_email_opcional.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
