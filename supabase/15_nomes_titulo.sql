-- =====================================================================
-- 15 — Nomes de pessoas em Title Case pt-BR (paciente, destinatário e nome do acesso), também no banco.
-- "rauan  COSTA" -> "Rauan Costa"; da/de/do/das/dos/e ficam em minúsculas (menos na 1ª palavra).
-- Não toca em e-mails, senhas, PIN, convênios (SUS, Unimed...) nem textos livres.
-- =====================================================================
create or replace function public._titulo_ptbr(p text) returns text
language plpgsql immutable set search_path = public as $$
declare v text := lower(btrim(regexp_replace(coalesce(p, ''), '\s+', ' ', 'g'))); w text; r text := ''; i int := 0; part text; c text;
begin
  if v = '' then return ''; end if;
  foreach w in array string_to_array(v, ' ') loop
    i := i + 1;
    if i > 1 and w in ('da', 'de', 'do', 'das', 'dos', 'e') then
      c := w;
    else
      c := '';                                          -- maiúscula no início da palavra e depois de hífen (Ana-Maria)
      foreach part in array string_to_array(w, '-') loop
        c := c || case when c = '' then '' else '-' end || upper(left(part, 1)) || substr(part, 2);
      end loop;
    end if;
    r := r || case when r = '' then '' else ' ' end || c;
  end loop;
  return r;
end $$;

do $mig$
declare x jsonb; def text;
begin
  for x in select * from jsonb_array_elements(jsonb_build_array(
    jsonb_build_object('f', 'public._validar_nome_paciente(text)', 'a', $a$  return v;$a$, 'n', $a$  return public._titulo_ptbr(v);$a$),
    jsonb_build_object('f', 'public.destinatario_salvar(bigint,text,text,boolean)', 'a', $a$v_nome text := btrim(coalesce(p_nome, ''))$a$, 'n', $a$v_nome text := public._titulo_ptbr(p_nome)$a$),
    jsonb_build_object('f', 'public.admin_cadastrar_perfil(text,text,text,text,text)', 'a', $a$btrim(p_nome)$a$, 'n', $a$public._titulo_ptbr(p_nome)$a$)
  )) loop
    def := pg_get_functiondef((x ->> 'f')::regprocedure);
    if position((x ->> 'n') in def) > 0 then continue; end if;
    if position((x ->> 'a') in def) = 0 then raise exception 'Trecho não encontrado em %: %', x ->> 'f', x ->> 'a'; end if;
    execute replace(def, x ->> 'a', x ->> 'n');
  end loop;
end $mig$;

-- Cadastros já existentes (destinatários e acessos; as guias ficam como foram gravadas, por causa da cadeia de hash).
update public.destinatarios set nome = public._titulo_ptbr(nome) where nome <> public._titulo_ptbr(nome);
update public.perfis set nome = public._titulo_ptbr(nome) where nome <> public._titulo_ptbr(nome);

create or replace function public._versao_esperada() returns int language sql immutable as $$ select 15 $$;
insert into public.schema_versao (versao, arquivo) values (15, '15_nomes_titulo.sql') on conflict (versao) do nothing;
select public._travar_permissoes();
