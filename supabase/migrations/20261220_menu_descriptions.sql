create table if not exists public.menu_item_descriptions (
  category text not null check (char_length(category) between 1 and 100),
  item text not null check (char_length(item) between 1 and 100),
  description text not null check (char_length(description) <= 500),
  updated_at timestamptz not null default now(),
  primary key (category, item)
);

alter table public.menu_item_descriptions enable row level security;
revoke all on table public.menu_item_descriptions from anon, authenticated;

create or replace function public.get_menu_item_descriptions()
returns jsonb
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'category', category,
        'item', item,
        'description', description
      ) order by category, item
    ),
    '[]'::jsonb
  )
  from public.menu_item_descriptions;
$$;

create or replace function public.save_menu_item_description(
  p_token text,
  p_category text,
  p_item text,
  p_description text
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions
as $$
declare
  category_value text := btrim(p_category);
  item_value text := btrim(p_item);
begin
  if p_token is null or not exists (
    select 1
    from public.integration_credentials
    where singleton
      and token_hash = encode(digest(convert_to(p_token, 'UTF8'), 'sha256'), 'hex')
  ) then
    raise exception using message = 'اعتبار همگام‌سازی نامعتبر است', errcode = '28000';
  end if;

  if category_value is null or char_length(category_value) not between 1 and 100
     or item_value is null or char_length(item_value) not between 1 and 100
     or p_description is null or char_length(p_description) > 500 then
    raise exception using message = 'اطلاعات توضیحات منو نامعتبر است', errcode = '22023';
  end if;

  insert into public.menu_item_descriptions (category, item, description, updated_at)
  values (category_value, item_value, p_description, now())
  on conflict (category, item) do update
    set description = excluded.description, updated_at = excluded.updated_at;

  return jsonb_build_object('category', category_value, 'item', item_value);
end;
$$;

revoke all on function public.get_menu_item_descriptions() from public;
grant execute on function public.get_menu_item_descriptions() to anon, authenticated;

revoke all on function public.save_menu_item_description(text, text, text, text) from public;
grant execute on function public.save_menu_item_description(text, text, text, text) to anon, authenticated;
