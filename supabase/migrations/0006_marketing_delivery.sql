create table public.campaign_content (
  id uuid primary key,
  sender uuid not null,
  fingerprint text not null,
  title text not null,
  html text not null,
  image_data text
);
alter table public.campaign_content enable row level security;
revoke all on public.campaign_content from public, anon, authenticated;
grant select(id,title,html,image_data) on public.campaign_content to authenticated;
alter table public.client_messages add column campaign_id uuid references public.campaign_content(id);
create index client_messages_campaign on public.client_messages(campaign_id);
create policy delivered_campaign on public.campaign_content for select to authenticated using (
  exists(select 1 from public.client_messages m where m.campaign_id=campaign_content.id)
);

create function public.send_campaign(request_id uuid, recipients uuid[], title text, html text, fallback text, image_data text)
returns int language plpgsql security definer set search_path='' as $$
declare actor uuid := auth.uid(); audience uuid[]; signature text; prior public.campaign_content;
begin
  perform pg_advisory_xact_lock(179913141);
  if not exists(select 1 from public.admin_allowlist where user_id=actor) or not public.client_cloud_enabled() then raise insufficient_privilege; end if;
  select array_agg(distinct uid order by uid) into audience from unnest(recipients) uid;
  if request_id is null or coalesce(cardinality(audience),0)=0 or
     title is null or length(trim(title)) not between 1 and 120 or
     html is null or length(html)>12000 or fallback is null or length(trim(fallback)) not between 1 and 2000 or
     (image_data is not null and (length(image_data)>700000 or image_data !~ '^(iVBORw0KGgo|/9j/)[A-Za-z0-9+/]*={0,2}$')) then
    raise exception 'Invalid campaign content or audience';
  end if;
  signature := encode(sha256(convert_to(jsonb_build_array(audience,title,html,fallback,image_data)::text,'UTF8')),'hex');
  select * into prior from public.campaign_content c where c.id=request_id;
  if found then
    if prior.sender=actor and prior.fingerprint=signature then return cardinality(audience); end if;
    raise exception 'Request already used';
  end if;
  if exists(select 1 from unnest(audience) uid left join auth.users u on u.id=uid
    left join public.client_blocks b on b.user_id=uid where u.id is null or b.user_id is not null) then
    raise exception 'Audience includes an unavailable client';
  end if;
  insert into public.campaign_content values(request_id,actor,signature,title,html,image_data);
  insert into public.client_messages(id,sender,recipient,body,campaign_id)
    select gen_random_uuid(),actor,uid,fallback,request_id from unnest(audience) uid;
  insert into public.admin_events(actor,operation) values(actor,'send_campaign');
  return cardinality(audience);
end $$;
revoke all on function public.send_campaign(uuid,uuid[],text,text,text,text) from public, anon;
grant execute on function public.send_campaign(uuid,uuid[],text,text,text,text) to authenticated;
