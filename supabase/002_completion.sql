begin;
-- Combinar progreso en una sola operación: dos equipos no se pisan sus logros.
create or replace function public.merge_learning_progress(p_done jsonb, p_lab boolean, p_achievements jsonb)
returns jsonb language plpgsql security invoker set search_path = '' as $$
declare r public.learning_progress;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if jsonb_typeof(p_done) <> 'array' or jsonb_array_length(p_done)>50 then raise exception 'Invalid progress'; end if;
 if exists(select 1 from jsonb_array_elements_text(p_done) x where x !~ '^[a-z0-9-]{1,40}$') then raise exception 'Invalid lesson'; end if;
 insert into public.learning_progress as old(user_id,done,lab,achievements)
 values(auth.uid(),p_done,coalesce(p_lab,false),jsonb_build_object('memory',p_achievements->'memory'='true'::jsonb,'paging',p_achievements->'paging'='true'::jsonb))
 on conflict(user_id) do update set
 done=(select coalesce(jsonb_agg(distinct x),'[]'::jsonb) from jsonb_array_elements(old.done||excluded.done) x),
 lab=old.lab or excluded.lab,
 achievements=jsonb_build_object('memory',coalesce(old.achievements->'memory'='true'::jsonb,false) or coalesce(excluded.achievements->'memory'='true'::jsonb,false),'paging',coalesce(old.achievements->'paging'='true'::jsonb,false) or coalesce(excluded.achievements->'paging'='true'::jsonb,false)),
 updated_at=now() returning * into r;
 return jsonb_build_object('done',r.done,'lab',r.lab,'achievements',r.achievements);
end $$;
revoke all on function public.merge_learning_progress(jsonb,boolean,jsonb) from public,anon;
grant execute on function public.merge_learning_progress(jsonb,boolean,jsonb) to authenticated;

-- Tablas internas, sin acceso directo desde la API de datos.
create schema if not exists nucleo_private;
revoke all on schema nucleo_private from public,anon,authenticated;
create table if not exists nucleo_private.bit_settings(
 id boolean primary key default true check(id),guard_hash text not null,
 daily_total integer not null default 100 check(daily_total between 1 and 1000),
 daily_visitor integer not null default 20 check(daily_visitor between 1 and 100),
 minute_visitor integer not null default 8 check(minute_visitor between 1 and 20)
);
create table if not exists nucleo_private.bit_usage(bucket text primary key,period timestamptz not null,used integer not null default 0);
revoke all on all tables in schema nucleo_private from public,anon,authenticated;

create or replace function public.reserve_bit_query(p_guard text,p_visitor text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare cfg nucleo_private.bit_settings; d timestamptz:=date_trunc('day',now() at time zone 'UTC') at time zone 'UTC'; m timestamptz:=date_trunc('minute',now()); g text; v text; b text; k text; n integer;
begin
 select * into cfg from nucleo_private.bit_settings where id=true;
 -- El llamador necesita un comprobante que solo conoce el servidor. No es la clave publicable.
 if p_guard is null or p_guard !~ '^[a-f0-9]{64}$' or cfg.guard_hash is null or encode(sha256(convert_to(p_guard,'UTF8')),'hex') <> cfg.guard_hash then raise exception 'Quota guard rejected'; end if;
 if p_visitor is null or p_visitor !~ '^[a-f0-9]{64}$' then raise exception 'Invalid visitor'; end if;
 perform pg_advisory_xact_lock(692047133);
 g:='all:'||d::text; v:='visitor:'||p_visitor||':'||d::text; b:='minute:'||p_visitor||':'||m::text;
 foreach k in array array[g,v,b] loop
  select used into n from nucleo_private.bit_usage where bucket=k;
  if coalesce(n,0)>=(case when k=g then cfg.daily_total when k=v then cfg.daily_visitor else cfg.minute_visitor end) then
   return jsonb_build_object('allowed',false,'reason',case when k=g then 'global' when k=v then 'visitor' else 'minute' end);
  end if;
 end loop;
 insert into nucleo_private.bit_usage(bucket,period,used) values(g,d,1),(v,d,1),(b,m,1) on conflict(bucket) do update set used=nucleo_private.bit_usage.used+1;
 delete from nucleo_private.bit_usage where period < now()-interval '2 days';
 return jsonb_build_object('allowed',true);
end $$;
revoke all on function public.reserve_bit_query(text,text) from public,anon,authenticated;
grant execute on function public.reserve_bit_query(text,text) to anon;
commit;
-- Aprovisionar guard_hash fuera del repositorio usando el secreto estable del servidor.
-- Activar BIT_CENTRAL_QUOTA=true solo después de esa configuración.
