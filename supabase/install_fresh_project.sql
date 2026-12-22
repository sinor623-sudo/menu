-- Beverly: fresh Supabase project installation.
-- Run only in a NEW, EMPTY Supabase project.
-- This creates tables, initial settings, reservation workflows, invoices, and menu descriptions.
begin;

-- ساختار پایه و جداول اولیه
create extension if not exists pgcrypto with schema extensions;

create table if not exists public.restaurant_tables (
  table_no integer primary key check (table_no between 1 and 9999),
  hall text not null,
  seats integer not null check (seats between 1 and 20),
  active boolean not null default true
);

insert into public.restaurant_tables (table_no, hall, seats)
values
  (1, 'سالن اصلی', 2),
  (2, 'سالن اصلی', 2),
  (3, 'سالن اصلی', 4),
  (4, 'سالن اصلی', 4),
  (5, 'سالن اصلی', 6),
  (6, 'سالن اصلی', 8),
  (7, 'تراس', 2),
  (8, 'تراس', 4),
  (9, 'تراس', 4),
  (10, 'VIP', 6),
  (11, 'VIP', 10)
on conflict (table_no) do nothing;

create table if not exists public.restaurant_settings (
  singleton boolean primary key default true check (singleton),
  sync_enabled boolean not null default false,
  last_sync_at timestamptz
);

create table if not exists public.integration_credentials (
  singleton boolean primary key default true check (singleton),
  token_hash text not null
);

insert into public.integration_credentials (singleton, token_hash)
values (true, '10b8dbda092d69d5b7896895af90f8fb5ab3e856e47fa83951af753cdb7a01a2')
on conflict (singleton) do nothing;

insert into public.restaurant_settings (singleton, sync_enabled)
values (true, false)
on conflict (singleton) do nothing;

create table if not exists public.reservations (
  id bigint generated always as identity primary key,
  table_no integer not null references public.restaurant_tables(table_no),
  service_day date not null,
  start_minute smallint not null check (start_minute between 0 and 1439),
  duration_minutes smallint not null check (duration_minutes between 1 and 1440),
  name text not null check (char_length(name) between 2 and 80),
  phone text not null default '' check (phone = '' or char_length(phone) between 8 and 16),
  guests smallint not null check (guests between 1 and 20),
  title text not null default '',
  occasion text not null default '',
  insta text not null default '',
  total bigint not null default 0 check (total >= 0),
  deposit bigint not null default 0 check (deposit >= 0),
  status text not null default 'confirmed' check (status in ('confirmed', 'reserved', 'busy', 'settled', 'cancelled')),
  active boolean not null default true,
  source text not null default 'online' check (source in ('online', 'staff')),
  source_id text unique,
  created_at timestamptz not null default now(),
  constraint reservation_day_start_valid check (start_minute + duration_minutes <= 1440)
);

alter table public.restaurant_tables enable row level security;
alter table public.restaurant_settings enable row level security;
alter table public.integration_credentials enable row level security;
alter table public.reservations enable row level security;

revoke all on table public.restaurant_tables from anon, authenticated;
revoke all on table public.restaurant_settings from anon, authenticated;
revoke all on table public.integration_credentials from anon, authenticated;
revoke all on table public.reservations from anon, authenticated;
revoke all on sequence public.reservations_id_seq from anon, authenticated;

create or replace function public.create_reservation(
  p_name text,
  p_phone text,
  p_day date,
  p_start_minute integer,
  p_duration_minutes integer,
  p_guests integer
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions
as $$
declare
  chosen_table public.restaurant_tables%rowtype;
  booking_id bigint;
  clean_name text := btrim(p_name);
  clean_phone text := regexp_replace(
    translate(btrim(p_phone), '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩', '01234567890123456789'),
    '[^0-9+]', '', 'g'
  );
  tehran_today date := (now() at time zone 'Asia/Tehran')::date;
begin
  if not exists (
    select 1 from public.restaurant_settings
    where singleton and sync_enabled and last_sync_at > now() - interval '2 minutes'
  ) then
    raise exception using message = 'رزرو آنلاین موقتاً غیرفعال است؛ همگام‌سازی رستوران در دسترس نیست', errcode = 'P0001';
  end if;

  if clean_name is null or char_length(clean_name) not between 2 and 80 then
    raise exception using message = 'نام را به‌درستی وارد کنید', errcode = '22023';
  end if;
  if clean_phone !~ '^[+]?[0-9]{8,15}$' then
    raise exception using message = 'شماره تماس را به‌درستی وارد کنید', errcode = '22023';
  end if;
  if p_day is null or p_day < tehran_today or p_day > tehran_today + 90 then
    raise exception using message = 'تاریخ رزرو باید از امروز تا ۹۰ روز آینده باشد', errcode = '22023';
  end if;
  if p_start_minute is null or p_start_minute < 720 or p_start_minute > 1410
     or p_start_minute % 30 <> 0 then
    raise exception using message = 'ساعت رزرو معتبر نیست', errcode = '22023';
  end if;
  if p_duration_minutes is null or p_duration_minutes not in (60, 90, 120, 180)
     or p_start_minute + p_duration_minutes > 1440 then
    raise exception using message = 'مدت رزرو معتبر نیست', errcode = '22023';
  end if;
  if p_guests is null or p_guests not between 1 and 20 then
    raise exception using message = 'تعداد نفرات باید بین ۱ تا ۲۰ باشد', errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(7110900123456789);

  if (select count(*) from public.reservations
      where service_day = p_day and phone = clean_phone and active and status <> 'cancelled') >= 3 then
    raise exception using message = 'برای این شماره، سقف رزرو روزانه تکمیل شده است', errcode = '22023';
  end if;

  select t.* into chosen_table
  from public.restaurant_tables t
  where t.active and t.seats >= p_guests
    and not exists (
      select 1
      from public.reservations r
      where r.table_no = t.table_no
        and r.service_day = p_day
        and r.active and r.status <> 'cancelled'
        and r.start_minute < p_start_minute + p_duration_minutes
        and r.start_minute + r.duration_minutes > p_start_minute
    )
  order by t.seats, t.table_no
  limit 1
  for update of t;

  if not found then
    raise exception using message = 'در این ساعت میز مناسبی خالی نیست؛ ساعت دیگری انتخاب کنید', errcode = 'P0001';
  end if;

  insert into public.reservations
    (table_no, service_day, start_minute, duration_minutes, name, phone, guests, source)
  values
    (chosen_table.table_no, p_day, p_start_minute, p_duration_minutes, clean_name, clean_phone, p_guests, 'online')
  returning id into booking_id;

  update public.reservations
  set source_id = 'online:' || booking_id::text
  where id = booking_id;

  return jsonb_build_object(
    'code', lpad(booking_id::text, 6, '0'),
    'table_no', chosen_table.table_no
  );
end;
$$;

revoke all on function public.create_reservation(text, text, date, integer, integer, integer) from public;
revoke all on function public.create_reservation(text, text, date, integer, integer, integer) from anon, authenticated;
grant execute on function public.create_reservation(text, text, date, integer, integer, integer) to anon, authenticated;

create or replace function public.sync_restaurant(
  p_token text,
  p_tables jsonb,
  p_bookings jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions
as $$
declare
  item record;
  existing_id bigint;
  online_rows jsonb;
begin
  if p_token is null or not exists (
    select 1
    from public.integration_credentials
    where singleton
      and token_hash = encode(digest(convert_to(p_token, 'UTF8'), 'sha256'), 'hex')
  ) then
    raise exception using message = 'اعتبار همگام‌سازی نامعتبر است', errcode = '28000';
  end if;
  if p_tables is null or p_bookings is null
     or jsonb_typeof(p_tables) <> 'array' or jsonb_array_length(p_tables) = 0
     or jsonb_typeof(p_bookings) <> 'array' then
    raise exception using message = 'داده‌ی همگام‌سازی نامعتبر است', errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(7110900123456789);

  for item in
    select * from jsonb_to_recordset(p_tables) as x(table_no integer, hall text, seats integer)
  loop
    if item.table_no not between 1 and 9999 or item.seats not between 1 and 20
       or btrim(coalesce(item.hall, '')) = '' then
      raise exception using message = 'اطلاعات میز نامعتبر است', errcode = '22023';
    end if;
    insert into public.restaurant_tables (table_no, hall, seats, active)
    values (item.table_no, btrim(item.hall), item.seats, true)
    on conflict (table_no) do update
      set hall = excluded.hall, seats = excluded.seats, active = true;
  end loop;

  for item in
    select distinct x.table_no, x.guests
    from jsonb_to_recordset(p_bookings) as x(table_no integer, guests integer)
  loop
    if item.table_no is not null and not exists (
      select 1 from public.restaurant_tables where table_no = item.table_no
    ) then
      insert into public.restaurant_tables (table_no, hall, seats, active)
      values (item.table_no, 'تاریخی', greatest(coalesce(item.guests, 1), 1), false);
    end if;
  end loop;

  update public.restaurant_tables t
  set active = false
  where not exists (
    select 1 from jsonb_to_recordset(p_tables) as x(table_no integer)
    where x.table_no = t.table_no
  );

  for item in
    select * from jsonb_to_recordset(p_bookings) as x(
      source_id text, table_no integer, service_day date, start_minute integer,
      duration_minutes integer, name text, phone text, guests integer,
      title text, occasion text, insta text, total bigint, deposit bigint,
      status text, active boolean
    )
  loop
    if item.source_id is null or item.source_id !~ '^(staff|online):[A-Za-z0-9_-]+$'
       or item.table_no is null or item.service_day is null or item.start_minute is null
       or item.duration_minutes is null or item.guests is null or item.name is null
       or item.status is null
       or item.status not in ('confirmed', 'reserved', 'busy', 'settled', 'cancelled')
       or item.start_minute not between 0 and 1439
       or item.duration_minutes not between 1 and 1440
       or item.start_minute + item.duration_minutes > 1440 then
      raise exception using message = 'اطلاعات رزرو همگام‌سازی‌شده نامعتبر است', errcode = '22023';
    end if;

    select id into existing_id
    from public.reservations
    where source_id = item.source_id;

    if coalesce(item.active, true) and item.status <> 'cancelled' then
      if not exists (
        select 1 from public.restaurant_tables
        where table_no = item.table_no and active and seats >= item.guests
      ) then
        raise exception using message = 'میز رزرو با چیدمان فعلی سازگار نیست', errcode = '22023';
      end if;
      if exists (
        select 1 from public.reservations r
        where r.table_no = item.table_no and r.service_day = item.service_day
          and r.active and r.status <> 'cancelled' and r.id <> coalesce(existing_id, -1)
          and r.start_minute < item.start_minute + item.duration_minutes
          and r.start_minute + r.duration_minutes > item.start_minute
      ) then
        raise exception using message = 'تداخل با رزرو آنلاین یا رزرو دیگری وجود دارد', errcode = '23P01';
      end if;
    end if;

    insert into public.reservations
      (table_no, service_day, start_minute, duration_minutes, name, phone, guests,
       title, occasion, insta, total, deposit, status, active, source, source_id)
    values
      (item.table_no, item.service_day, item.start_minute, item.duration_minutes,
       btrim(item.name), coalesce(item.phone, ''), item.guests,
       coalesce(item.title, ''), coalesce(item.occasion, ''), coalesce(item.insta, ''),
       coalesce(item.total, 0), coalesce(item.deposit, 0), item.status,
       coalesce(item.active, true), split_part(item.source_id, ':', 1), item.source_id)
    on conflict (source_id) do update
      set table_no = excluded.table_no, service_day = excluded.service_day,
          start_minute = excluded.start_minute, duration_minutes = excluded.duration_minutes,
          name = excluded.name, phone = excluded.phone, guests = excluded.guests,
          title = excluded.title, occasion = excluded.occasion, insta = excluded.insta,
          total = excluded.total, deposit = excluded.deposit,
          status = excluded.status, active = excluded.active, source = excluded.source;
  end loop;

  update public.restaurant_settings
  set sync_enabled = true, last_sync_at = now()
  where singleton;

  select coalesce(jsonb_agg(to_jsonb(r) order by r.service_day, r.start_minute), '[]'::jsonb)
  into online_rows
  from public.reservations r
  where r.source = 'online'
    and r.service_day >= (now() at time zone 'Asia/Tehran')::date - 1;

  return online_rows;
end;
$$;

revoke all on function public.sync_restaurant(text, jsonb, jsonb) from public;
grant execute on function public.sync_restaurant(text, jsonb, jsonb) to anon, authenticated;

-- رزرو آنلاین و تأیید مدیر
alter table public.restaurant_settings
  add column if not exists deposit_amount bigint not null default 5000000
    check (deposit_amount between 0 and 1000000000000),
  add column if not exists payment_info text not null default ''
    check (char_length(payment_info) <= 500);

alter table public.reservations
  alter column table_no drop not null,
  add column if not exists required_deposit bigint not null default 5000000
    check (required_deposit between 0 and 1000000000000),
  add column if not exists public_code text;

update public.reservations
set public_code = 'BV-' || upper(encode(extensions.gen_random_bytes(5), 'hex'))
where public_code is null;

alter table public.reservations
  alter column public_code set not null;

create unique index if not exists reservations_public_code_idx
  on public.reservations(public_code);

alter table public.reservations
  alter column public_code set default ('BV-' || upper(encode(extensions.gen_random_bytes(5), 'hex')));

alter table public.reservations drop constraint if exists reservations_status_check;
alter table public.reservations
  add constraint reservations_status_check
  check (status in ('pending', 'confirmed', 'reserved', 'busy', 'settled', 'rejected', 'cancelled'));

create or replace function public.create_reservation(
  p_name text,
  p_phone text,
  p_day date,
  p_start_minute integer,
  p_duration_minutes integer,
  p_guests integer
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions
as $$
declare
  booking_id bigint;
  clean_name text := btrim(p_name);
  clean_phone text := regexp_replace(
    translate(btrim(p_phone), '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩', '01234567890123456789'),
    '[^0-9+]', '', 'g'
  );
  tehran_today date := (now() at time zone 'Asia/Tehran')::date;
  deposit_value bigint;
begin
  if clean_name is null or char_length(clean_name) not between 2 and 80 then
    raise exception using message = 'نام را به‌درستی وارد کنید', errcode = '22023';
  end if;
  if clean_phone !~ '^[+]?[0-9]{8,15}$' then
    raise exception using message = 'شماره تماس را به‌درستی وارد کنید', errcode = '22023';
  end if;
  if p_day is null or p_day < tehran_today or p_day > tehran_today + 14 then
    raise exception using message = 'تاریخ رزرو باید از امروز تا دو هفته‌ی آینده باشد', errcode = '22023';
  end if;
  if p_start_minute is null or p_start_minute < 720 or p_start_minute > 1410
     or p_start_minute % 30 <> 0 then
    raise exception using message = 'ساعت رزرو معتبر نیست', errcode = '22023';
  end if;
  if p_duration_minutes is null or p_duration_minutes not in (60, 90, 120, 180)
     or p_start_minute + p_duration_minutes > 1440 then
    raise exception using message = 'مدت رزرو معتبر نیست', errcode = '22023';
  end if;
  if p_guests is null or p_guests not between 1 and 20 then
    raise exception using message = 'تعداد نفرات باید بین ۱ تا ۲۰ باشد', errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(7110900123456789);

  if (
    select count(*) from public.reservations
    where service_day = p_day and phone = clean_phone
      and status not in ('rejected', 'cancelled')
  ) >= 3 then
    raise exception using message = 'برای این شماره، سقف سه درخواست در روز تکمیل شده است', errcode = '22023';
  end if;

  select deposit_amount into deposit_value
  from public.restaurant_settings where singleton;
  deposit_value := coalesce(deposit_value, 5000000);

  insert into public.reservations
    (table_no, service_day, start_minute, duration_minutes, name, phone,
     guests, required_deposit, status, active, source)
  values
    (null, p_day, p_start_minute, p_duration_minutes, clean_name, clean_phone,
     p_guests, deposit_value, 'pending', true, 'online')
  returning id into booking_id;

  update public.reservations
  set source_id = 'online:' || booking_id::text
  where id = booking_id;

  return jsonb_build_object(
    'code', (select public_code from public.reservations where id = booking_id),
    'status', 'pending',
    'required_deposit', deposit_value
  );
end;
$$;

create or replace function public.reservation_status(p_code text, p_phone text)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  booking public.reservations%rowtype;
  clean_phone text := regexp_replace(
    translate(btrim(p_phone), '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩', '01234567890123456789'),
    '[^0-9+]', '', 'g'
  );
begin
  if p_code is null or p_code !~* '^BV-[0-9A-F]{10}$' then
    raise exception using message = 'شماره پیگیری یا تلفن درست نیست', errcode = '22023';
  end if;
  select * into booking
  from public.reservations
  where public_code = upper(p_code) and phone = clean_phone and source = 'online';
  if not found then
    raise exception using message = 'رزروی با این شماره پیگیری و تلفن پیدا نشد', errcode = 'P0002';
  end if;
  return jsonb_build_object(
    'code', booking.public_code,
    'name', booking.name,
    'day', booking.service_day,
    'start_minute', booking.start_minute,
    'duration_minutes', booking.duration_minutes,
    'guests', booking.guests,
    'table_no', booking.table_no,
    'status', booking.status,
    'required_deposit', booking.required_deposit,
    'payment_info', case when not is_onsite and booking.status in ('reserved', 'busy', 'settled')
      then coalesce((select payment_info from public.restaurant_settings where singleton), '')
      else '' end
  );
end;
$$;

create or replace function public.review_reservation(
  p_token text,
  p_id bigint,
  p_approve boolean
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions
as $$
declare
  requested public.reservations%rowtype;
  selected_table public.restaurant_tables%rowtype;
begin
  if p_token is null or not exists (
    select 1 from public.integration_credentials
    where singleton
      and token_hash = encode(digest(convert_to(p_token, 'UTF8'), 'sha256'), 'hex')
  ) then
    raise exception using message = 'اعتبار همگام‌سازی نامعتبر است', errcode = '28000';
  end if;
  if p_id is null or p_approve is null then
    raise exception using message = 'درخواست بررسی نامعتبر است', errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(7110900123456789);

  select * into requested
  from public.reservations
  where id = p_id and source = 'online'
  for update;
  if not found or requested.status <> 'pending' then
    raise exception using message = 'این درخواست قبلاً بررسی شده یا پیدا نشد', errcode = 'P0002';
  end if;

  if not p_approve then
    update public.reservations
    set status = 'rejected', active = false
    where id = p_id;
    return jsonb_build_object('code', requested.public_code, 'status', 'rejected');
  end if;

  select t.* into selected_table
  from public.restaurant_tables t
  where t.active and t.seats >= requested.guests
    and not exists (
      select 1
      from public.reservations r
      where r.table_no = t.table_no
        and r.service_day = requested.service_day
        and r.active and r.status not in ('pending', 'rejected', 'cancelled')
        and r.start_minute < requested.start_minute + requested.duration_minutes
        and r.start_minute + r.duration_minutes > requested.start_minute
    )
  order by t.seats, t.table_no
  limit 1
  for update of t;

  if not found then
    raise exception using message = 'در چیدمان فعلی میز مناسبی خالی نیست؛ درخواست همچنان در انتظار بررسی است', errcode = 'P0001';
  end if;

  update public.reservations
  set table_no = selected_table.table_no, status = 'reserved', active = true
  where id = p_id;
  return jsonb_build_object(
    'code', requested.public_code,
    'status', 'reserved',
    'table_no', selected_table.table_no,
    'required_deposit', requested.required_deposit
  );
end;
$$;

create or replace function public.sync_restaurant_v2(
  p_token text,
  p_tables jsonb,
  p_bookings jsonb,
  p_settings jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions
as $$
declare
  item record;
  existing_id bigint;
  online_rows jsonb;
  request_rows jsonb;
  deposit_value bigint;
  payment_value text;
begin
  if p_token is null or not exists (
    select 1 from public.integration_credentials
    where singleton
      and token_hash = encode(digest(convert_to(p_token, 'UTF8'), 'sha256'), 'hex')
  ) then
    raise exception using message = 'اعتبار همگام‌سازی نامعتبر است', errcode = '28000';
  end if;
  if p_tables is null or p_bookings is null or p_settings is null
     or jsonb_typeof(p_tables) <> 'array' or jsonb_array_length(p_tables) = 0
     or jsonb_typeof(p_bookings) <> 'array' or jsonb_typeof(p_settings) <> 'object' then
    raise exception using message = 'داده‌ی همگام‌سازی نامعتبر است', errcode = '22023';
  end if;

  deposit_value := (p_settings->>'deposit_amount')::bigint;
  payment_value := coalesce(p_settings->>'payment_info', '');
  if deposit_value not between 0 and 1000000000000 or char_length(payment_value) > 500 then
    raise exception using message = 'تنظیمات پرداخت نامعتبر است', errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(7110900123456789);

  for item in
    select * from jsonb_to_recordset(p_tables) as x(table_no integer, hall text, seats integer)
  loop
    if item.table_no not between 1 and 9999 or item.seats not between 1 and 20
       or btrim(coalesce(item.hall, '')) = '' then
      raise exception using message = 'اطلاعات میز نامعتبر است', errcode = '22023';
    end if;
    insert into public.restaurant_tables (table_no, hall, seats, active)
    values (item.table_no, btrim(item.hall), item.seats, true)
    on conflict (table_no) do update
      set hall = excluded.hall, seats = excluded.seats, active = true;
  end loop;

  for item in
    select distinct x.table_no, x.guests
    from jsonb_to_recordset(p_bookings) as x(table_no integer, guests integer)
  loop
    if item.table_no is not null and not exists (
      select 1 from public.restaurant_tables where table_no = item.table_no
    ) then
      insert into public.restaurant_tables (table_no, hall, seats, active)
      values (item.table_no, 'تاریخی', greatest(coalesce(item.guests, 1), 1), false);
    end if;
  end loop;

  update public.restaurant_tables t
  set active = false
  where not exists (
    select 1 from jsonb_to_recordset(p_tables) as x(table_no integer)
    where x.table_no = t.table_no
  );

  for item in
    select * from jsonb_to_recordset(p_bookings) as x(
      source_id text, table_no integer, service_day date, start_minute integer,
      duration_minutes integer, name text, phone text, guests integer,
      title text, occasion text, insta text, total bigint, deposit bigint,
      status text, active boolean
    )
  loop
    if item.source_id is null or item.source_id !~ '^(staff|online):[A-Za-z0-9_-]+$'
       or item.table_no is null or item.service_day is null or item.start_minute is null
       or item.duration_minutes is null or item.guests is null or item.name is null
       or item.status is null or item.status not in ('confirmed', 'reserved', 'busy', 'settled', 'cancelled')
       or item.start_minute not between 0 and 1439 or item.duration_minutes not between 1 and 1440
       or item.start_minute + item.duration_minutes > 1440 then
      raise exception using message = 'اطلاعات رزرو همگام‌سازی‌شده نامعتبر است', errcode = '22023';
    end if;

    select id into existing_id from public.reservations where source_id = item.source_id;
    if coalesce(item.active, true) and item.status <> 'cancelled' and exists (
      select 1 from public.reservations r
      where r.table_no = item.table_no and r.service_day = item.service_day
        and r.active and r.status not in ('pending', 'rejected', 'cancelled')
        and r.id <> coalesce(existing_id, -1)
        and r.start_minute < item.start_minute + item.duration_minutes
        and r.start_minute + r.duration_minutes > item.start_minute
    ) then
      raise exception using message = 'تداخل بین رزرو محلی و رزرو آنلاین وجود دارد', errcode = '23P01';
    end if;

    insert into public.reservations
      (table_no, service_day, start_minute, duration_minutes, name, phone, guests,
       title, occasion, insta, total, deposit, status, active, source, source_id)
    values
      (item.table_no, item.service_day, item.start_minute, item.duration_minutes,
       btrim(item.name), coalesce(item.phone, ''), item.guests,
       coalesce(item.title, ''), coalesce(item.occasion, ''), coalesce(item.insta, ''),
       coalesce(item.total, 0), coalesce(item.deposit, 0), item.status,
       coalesce(item.active, true), split_part(item.source_id, ':', 1), item.source_id)
    on conflict (source_id) do update
      set table_no = excluded.table_no, service_day = excluded.service_day,
          start_minute = excluded.start_minute, duration_minutes = excluded.duration_minutes,
          name = excluded.name, phone = excluded.phone, guests = excluded.guests,
          title = excluded.title, occasion = excluded.occasion, insta = excluded.insta,
          total = excluded.total, deposit = excluded.deposit,
          status = excluded.status, active = excluded.active, source = excluded.source;
  end loop;

  update public.restaurant_settings
  set sync_enabled = true, last_sync_at = now(),
      deposit_amount = deposit_value, payment_info = payment_value
  where singleton;

  select coalesce(jsonb_agg(to_jsonb(r) order by r.service_day, r.start_minute), '[]'::jsonb)
  into online_rows
  from public.reservations r
  where r.source = 'online' and r.status in ('reserved', 'busy', 'settled', 'cancelled')
    and r.service_day >= (now() at time zone 'Asia/Tehran')::date - 1;

  select coalesce(jsonb_agg(jsonb_build_object(
    'id', r.id,
    'code', r.public_code,
    'name', r.name,
    'phone', r.phone,
    'service_day', r.service_day,
    'start_minute', r.start_minute,
    'duration_minutes', r.duration_minutes,
    'guests', r.guests,
    'required_deposit', r.required_deposit
  ) order by r.created_at), '[]'::jsonb)
  into request_rows
  from public.reservations r
  where r.source = 'online' and r.status = 'pending';

  return jsonb_build_object('reservations', online_rows, 'requests', request_rows);
end;
$$;

revoke all on function public.create_reservation(text, text, date, integer, integer, integer) from public;
grant execute on function public.create_reservation(text, text, date, integer, integer, integer) to anon, authenticated;

revoke all on function public.reservation_status(text, text) from public;
grant execute on function public.reservation_status(text, text) to anon, authenticated;

revoke all on function public.review_reservation(text, bigint, boolean) from public;
grant execute on function public.review_reservation(text, bigint, boolean) to anon, authenticated;

revoke all on function public.sync_restaurant_v2(text, jsonb, jsonb, jsonb) from public;
grant execute on function public.sync_restaurant_v2(text, jsonb, jsonb, jsonb) to anon, authenticated;

revoke all on function public.sync_restaurant(text, jsonb, jsonb) from public, anon, authenticated;

-- فاکتور و رسید مشتری
create table if not exists public.reservation_menu_catalog (
  item_name text not null,
  category text not null,
  unit_price_toman bigint not null check (unit_price_toman > 0),
  primary key (item_name, category)
);

insert into public.reservation_menu_catalog (item_name, category, unit_price_toman) values
  ('پیتزا مخصوص بورلی', 'پیتزاها', 1450000),
  ('پیتزا چیکن باربیکیو', 'پیتزاها', 1100000),
  ('پیتزا چانو', 'پیتزاها', 1400000),
  ('پیتزا سیر و استیک', 'پیتزاها', 1400000),
  ('پیتزا رست بیف', 'پیتزاها', 1300000),
  ('پیتزا پپرونی', 'پیتزاها', 1050000),
  ('پیتزا چیکن پستو', 'پیتزاها', 1250000),
  ('دیس شاهانه بورلی (۵ نفره)', 'غذای ایرانی', 7200000),
  ('دیس مخصوص (۳ نفره)', 'غذای ایرانی', 5400000),
  ('چلو برگ مخصوص', 'غذای ایرانی', 2050000),
  ('چلو ماهیچه گوسفندی', 'غذای ایرانی', 2300000),
  ('چلو پس‌گردنی گوسفندی', 'غذای ایرانی', 2300000),
  ('چلو کباب بختیاری', 'غذای ایرانی', 1700000),
  ('چلو کوبیده مخصوص', 'غذای ایرانی', 1150000),
  ('چلو جوجه‌کباب مخصوص', 'غذای ایرانی', 950000),
  ('خوراک کوبیده', 'غذای ایرانی', 900000),
  ('خوراک جوجه', 'غذای ایرانی', 750000),
  ('بال و ماهیچه', 'غذای ایرانی', 700000),
  ('برنج ایرانی', 'غذای ایرانی', 250000),
  ('پاستا چیکن آلفردو', 'غذای فرنگی', 850000),
  ('پاستا بیف آلفردو', 'غذای فرنگی', 950000),
  ('سالاد سزار گریل', 'غذای فرنگی', 790000),
  ('سالاد سزار سوخاری', 'غذای فرنگی', 890000),
  ('استیک چیکن', 'استیک، سوخاری و کالزونه', 1150000),
  ('سوخاری ۲ تکه', 'استیک، سوخاری و کالزونه', 720000),
  ('سوخاری ۳ تکه', 'استیک، سوخاری و کالزونه', 870000),
  ('کالزونه (پیده) چیکن', 'استیک، سوخاری و کالزونه', 1100000),
  ('کالزونه (پیده) رست بیف', 'استیک، سوخاری و کالزونه', 1350000),
  ('برگر مخصوص بورلی', 'برگر', 1050000),
  ('ماشروم برگر', 'برگر', 950000),
  ('چیز برگر', 'برگر', 880000),
  ('کلاسیک برگر', 'برگر', 850000),
  ('چیکن برگر', 'برگر', 730000),
  ('سیب‌زمینی قارچ و بیکن', 'پیش غذا', 590000),
  ('سیب‌زمینی پنیری', 'پیش غذا', 490000),
  ('سیب‌زمینی کلاسیک', 'پیش غذا', 330000),
  ('سوپ خامه‌ای', 'پیش غذا', 200000),
  ('سالاد فصل', 'پیش غذا', 190000),
  ('سالاد کلم', 'پیش غذا', 250000),
  ('ماست و خیار', 'پیش غذا', 150000),
  ('زیتون سبز', 'پیش غذا', 200000),
  ('زیتون پرورده', 'پیش غذا', 280000),
  ('قهوه ترک', 'نوشیدنی گرم', 280000),
  ('اسپرسو اسپشیال', 'نوشیدنی گرم', 250000),
  ('لاته', 'نوشیدنی گرم', 320000),
  ('کاپوچینو', 'نوشیدنی گرم', 270000),
  ('آمریکانو اسپشیال', 'نوشیدنی گرم', 230000),
  ('موکا', 'نوشیدنی گرم', 280000),
  ('هات چاکلت', 'نوشیدنی گرم', 310000),
  ('وایت چاکلت', 'نوشیدنی گرم', 310000),
  ('کارامل ماکیاتو', 'نوشیدنی گرم', 290000),
  ('چای ماسالا', 'نوشیدنی گرم', 260000),
  ('آیس آمریکانو اسپشیال', 'نوشیدنی سرد', 260000),
  ('آیس لاته', 'نوشیدنی سرد', 270000),
  ('آیس موکا', 'نوشیدنی سرد', 270000),
  ('آفوگاتو', 'نوشیدنی سرد', 285000),
  ('بلک بری', 'نوشیدنی سرد', 260000),
  ('آیس کارامل ماکیاتو', 'نوشیدنی سرد', 275000),
  ('آب پرتقال', 'نوشیدنی طبیعی', 270000),
  ('آب آناناس', 'نوشیدنی طبیعی', 310000),
  ('آب هندوانه', 'نوشیدنی طبیعی', 175000),
  ('آب طالبی', 'نوشیدنی طبیعی', 240000),
  ('شیرموز', 'نوشیدنی طبیعی', 290000),
  ('آب انبه', 'نوشیدنی طبیعی', 330000),
  ('شیک توت‌فرنگی', 'شیک‌ها', 340000),
  ('شیک نوتلا', 'شیک‌ها', 390000),
  ('شیک کارامل', 'شیک‌ها', 340000),
  ('شیک کره بادام‌زمینی', 'شیک‌ها', 360000),
  ('لوتوس', 'شیک‌ها', 370000),
  ('شیک انبه', 'شیک‌ها', 340000),
  ('شیک شکلاتی موز', 'شیک‌ها', 380000),
  ('شیک اسپرسو', 'شیک‌ها', 330000),
  ('معجون', 'شیک‌ها', 480000),
  ('بستنی مخصوص بورلی', 'شیک‌ها', 450000),
  ('توت‌فرنگی آناناس', 'اسموتی‌ها', 340000),
  ('پرتقال انبه', 'اسموتی‌ها', 320000),
  ('پرتقال آناناس', 'اسموتی‌ها', 290000),
  ('استوایی', 'اسموتی‌ها', 370000),
  ('موز ملون', 'اسموتی‌ها', 330000),
  ('بلوهاوایی', 'موکتل‌ها', 310000),
  ('موهیتو', 'موکتل‌ها', 280000),
  ('لیموناد', 'موکتل‌ها', 260000),
  ('انبه', 'موکتل‌ها', 300000),
  ('بلوبری', 'موکتل‌ها', 310000),
  ('استوایی', 'موکتل‌ها', 350000),
  ('تیرامیسو', 'دسرها', 280000),
  ('کیک خیس شکلاتی', 'دسرها', 290000),
  ('چیزکیک نوتلا', 'دسرها', 310000),
  ('کیک پسته‌ای', 'دسرها', 320000),
  ('نوشابه فلزی', 'نوشیدنی', 100000),
  ('دلستر فلزی', 'نوشیدنی', 140000),
  ('دوغ فلزی', 'نوشیدنی', 110000),
  ('آب معدنی', 'نوشیدنی', 50000),
  ('آب معدنی شیشه‌ای', 'نوشیدنی', 70000),
  ('سرویس معمولی', 'چایخانه', 575000),
  ('سرویس VIP', 'چایخانه', 745000),
  ('چای قوری', 'چایخانه', 250000),
  ('میکس زعفرانی', 'دمنوش و چای', 350000),
  ('چای بابونه', 'دمنوش و چای', 170000),
  ('گل‌گاوزبان', 'دمنوش و چای', 180000),
  ('قلیان سرویس معمولی', 'قلیان', 1150000),
  ('قلیان سرویس VIP', 'قلیان', 1490000)
on conflict (item_name, category) do update
set unit_price_toman = excluded.unit_price_toman;

create sequence if not exists public.reservation_invoice_number_seq;

create table if not exists public.reservation_invoices (
  id bigint generated always as identity primary key,
  reservation_id bigint not null unique references public.reservations(id) on delete restrict,
  invoice_number text not null unique,
  revision integer not null check (revision > 0),
  status text not null check (status in ('issued', 'voided')),
  items jsonb not null check (jsonb_typeof(items) = 'array'),
  food_total_toman bigint not null check (food_total_toman >= 0),
  deposit_toman bigint not null check (deposit_toman >= 0),
  total_toman bigint not null check (total_toman >= 0),
  paid_toman bigint not null check (paid_toman >= 0),
  receipt_data bytea,
  receipt_mime text,
  receipt_filename text,
  receipt_sha256 text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint reservation_invoice_balance_check check (total_toman = food_total_toman + deposit_toman),
  constraint reservation_invoice_receipt_check check (
    (receipt_data is null and receipt_mime is null and receipt_filename is null and receipt_sha256 is null)
    or (receipt_data is not null and receipt_mime is not null and receipt_filename is not null and receipt_sha256 is not null)
  )
);

create table if not exists public.reservation_invoice_events (
  id bigint generated always as identity primary key,
  invoice_id bigint not null references public.reservation_invoices(id) on delete restrict,
  reservation_id bigint not null references public.reservations(id) on delete restrict,
  invoice_number text not null,
  revision integer not null,
  event_type text not null check (event_type in ('new', 'amended', 'voided')),
  payload jsonb not null,
  receipt_data bytea,
  receipt_mime text,
  receipt_filename text,
  created_at timestamptz not null default now(),
  acknowledged_at timestamptz,
  constraint reservation_invoice_event_receipt_check check (
    (receipt_data is null and receipt_mime is null and receipt_filename is null)
    or (receipt_data is not null and receipt_mime is not null and receipt_filename is not null)
  )
);

create index if not exists reservation_invoice_events_pending_idx
  on public.reservation_invoice_events(id) where acknowledged_at is null;

alter table public.reservation_invoices enable row level security;
alter table public.reservation_invoice_events enable row level security;
revoke all on public.reservation_invoices, public.reservation_invoice_events
  from public, anon, authenticated;
alter table public.reservation_menu_catalog enable row level security;
revoke all on public.reservation_menu_catalog from public, anon, authenticated;
revoke all on sequence public.reservation_invoice_number_seq,
  public.reservation_invoices_id_seq, public.reservation_invoice_events_id_seq
  from public, anon, authenticated;

create or replace function public.save_reservation_invoice(
  p_code text,
  p_phone text,
  p_items jsonb,
  p_paid_toman bigint,
  p_receipt_base64 text,
  p_receipt_mime text,
  p_receipt_filename text,
  p_action text default 'save'
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions
as $$
declare
  booking public.reservations%rowtype;
  current_invoice public.reservation_invoices%rowtype;
  invoice_id bigint;
  new_invoice_number text;
  normalized_items jsonb;
  food_total bigint;
  deposit_value bigint;
  total_value bigint;
  paid_value bigint;
  receipt_value bytea;
  receipt_hash text;
  receipt_mime_value text;
  receipt_filename_value text;
  next_revision integer;
  change_type text;
  event_payload jsonb;
  order_line record;
  has_invoice boolean;
  normalized_phone text := regexp_replace(
    translate(btrim(p_phone), '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩', '01234567890123456789'),
    '[^0-9+]', '', 'g'
  );
  deadline timestamptz;
begin
  if p_code is null or p_code !~* '^BV-[0-9A-F]{10}$'
     or normalized_phone !~ '^[+]?[0-9]{8,15}$' then
    raise exception using message = 'شماره پیگیری یا تلفن درست نیست', errcode = '22023';
  end if;

  select * into booking
  from public.reservations
  where public_code = upper(p_code) and phone = normalized_phone and source = 'online'
  for update;
  if not found then
    raise exception using message = 'رزروی با این شماره پیگیری و تلفن پیدا نشد', errcode = 'P0002';
  end if;
  if booking.status not in ('reserved', 'busy', 'settled') then
    raise exception using message = 'برای رزرو تأییدنشده امکان ثبت فاکتور وجود ندارد', errcode = 'P0001';
  end if;

  deadline := ((booking.service_day + time '00:00') at time zone 'Asia/Tehran')
    + booking.start_minute * interval '1 minute' - interval '3 hours';
  if now() >= deadline then
    raise exception using message = 'مهلت ویرایش فاکتور، سه ساعت پیش از رزرو، تمام شده است', errcode = 'P0001';
  end if;
  if p_action is null or p_action not in ('save', 'void') then
    raise exception using message = 'درخواست فاکتور نامعتبر است', errcode = '22023';
  end if;

  select * into current_invoice
  from public.reservation_invoices
  where reservation_id = booking.id
  for update;
  has_invoice := found;

  if p_action = 'void' then
    if not has_invoice or current_invoice.status = 'voided' then
      raise exception using message = 'فاکتور فعالی برای ابطال وجود ندارد', errcode = 'P0002';
    end if;
    next_revision := current_invoice.revision + 1;
    update public.reservation_invoices
    set status = 'voided', revision = next_revision, updated_at = now()
    where id = current_invoice.id;
    event_payload := jsonb_build_object(
      'code', booking.public_code, 'name', booking.name, 'phone', booking.phone,
      'service_day', booking.service_day, 'start_minute', booking.start_minute,
      'invoice_number', current_invoice.invoice_number, 'revision', next_revision,
      'event_type', 'voided', 'status', 'voided',
      'items', current_invoice.items, 'food_total_toman', current_invoice.food_total_toman,
      'deposit_toman', current_invoice.deposit_toman, 'total_toman', current_invoice.total_toman,
      'paid_toman', current_invoice.paid_toman,
      'balance_toman', current_invoice.total_toman - current_invoice.paid_toman
    );
    insert into public.reservation_invoice_events
      (invoice_id, reservation_id, invoice_number, revision, event_type, payload)
    values
      (current_invoice.id, booking.id, current_invoice.invoice_number, next_revision, 'voided', event_payload);
    return jsonb_build_object(
      'invoice_number', current_invoice.invoice_number, 'revision', next_revision,
      'event_type', 'voided', 'status', 'voided'
    );
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) > 80 then
    raise exception using message = 'اقلام فاکتور معتبر نیست', errcode = '22023';
  end if;
  if p_paid_toman is null or p_paid_toman < 0 or p_paid_toman > 1000000000 then
    raise exception using message = 'مبلغ واریزی معتبر نیست', errcode = '22023';
  end if;
  if p_receipt_base64 is null then
    receipt_value := case when has_invoice then current_invoice.receipt_data else null end;
    receipt_mime_value := case when has_invoice then current_invoice.receipt_mime else null end;
    receipt_filename_value := case when has_invoice then current_invoice.receipt_filename else null end;
  else
    if length(p_receipt_base64) < 4 or length(p_receipt_base64) > 2800000
       or length(p_receipt_base64) % 4 <> 0
       or p_receipt_base64 !~ '^[A-Za-z0-9+/]*={0,2}$'
       or p_receipt_mime is null
       or p_receipt_mime not in ('image/jpeg', 'image/png', 'image/webp', 'application/pdf')
       or p_receipt_filename is null or p_receipt_filename !~ '^[A-Za-z0-9._-]{1,120}$' then
      raise exception using message = 'فایل رسید نامعتبر است یا حجم آن بیش از حد مجاز است', errcode = '22023';
    end if;
    receipt_value := decode(p_receipt_base64, 'base64');
    receipt_mime_value := p_receipt_mime;
    receipt_filename_value := p_receipt_filename;
    if octet_length(receipt_value) > 2097152 then
      raise exception using message = 'حجم رسید باید حداکثر ۲ مگابایت باشد', errcode = '22023';
    end if;
  end if;
  if p_paid_toman > 0 and receipt_value is null then
    raise exception using message = 'برای ثبت مبلغ واریزی، تصویر رسید لازم است', errcode = '22023';
  end if;

  select
    coalesce(jsonb_agg(jsonb_build_object(
      'name', btrim(x.name),
      'category', btrim(x.category),
      'quantity', x.quantity,
      'unit_price_toman', x.unit_price_toman,
      'line_total_toman', x.quantity::bigint * x.unit_price_toman
    ) order by x.ordinality), '[]'::jsonb),
    coalesce(sum(x.quantity::bigint * x.unit_price_toman), 0)
  into normalized_items, food_total
  from jsonb_to_recordset(p_items) with ordinality
    as x(name text, category text, quantity integer, unit_price_toman bigint, ordinality bigint)
  where true;

  for order_line in
    select * from jsonb_to_recordset(p_items)
      as x(name text, category text, quantity integer, unit_price_toman bigint)
  loop
    if order_line.name is null or char_length(btrim(order_line.name)) not between 1 and 100
       or order_line.category is null or char_length(btrim(order_line.category)) not between 1 and 80
       or order_line.quantity is null or order_line.quantity not between 1 and 20
       or order_line.unit_price_toman is null or order_line.unit_price_toman not between 1 and 100000000
       or not exists (
         select 1 from public.reservation_menu_catalog item
         where item.item_name = btrim(order_line.name)
           and item.category = btrim(order_line.category)
           and item.unit_price_toman = order_line.unit_price_toman
       ) and not (
         has_invoice and current_invoice.status = 'issued'
         and exists (
           select 1
           from jsonb_to_recordset(current_invoice.items)
             as saved(name text, category text, unit_price_toman bigint)
           where saved.name = btrim(order_line.name)
             and saved.category = btrim(order_line.category)
             and saved.unit_price_toman = order_line.unit_price_toman
         )
       ) then
      raise exception using message = 'یکی از اقلام سفارش معتبر نیست', errcode = '22023';
    end if;
  end loop;

  if food_total > 100000000000 then
    raise exception using message = 'مبلغ فاکتور بیش از حد مجاز است', errcode = '22023';
  end if;
  deposit_value := round(booking.required_deposit::numeric / 10)::bigint;
  total_value := food_total + deposit_value;
  paid_value := p_paid_toman;
  receipt_hash := case when receipt_value is null then null
    else encode(digest(receipt_value, 'sha256'), 'hex') end;

  if has_invoice and current_invoice.status = 'issued'
     and current_invoice.items = normalized_items
     and current_invoice.paid_toman = paid_value
     and current_invoice.receipt_sha256 is not distinct from receipt_hash
     and current_invoice.receipt_mime is not distinct from receipt_mime_value
     and current_invoice.receipt_filename is not distinct from receipt_filename_value then
    return jsonb_build_object(
      'invoice_number', current_invoice.invoice_number, 'revision', current_invoice.revision,
      'event_type', 'unchanged', 'status', current_invoice.status,
      'food_total_toman', current_invoice.food_total_toman,
      'deposit_toman', current_invoice.deposit_toman, 'total_toman', current_invoice.total_toman,
      'paid_toman', current_invoice.paid_toman,
      'balance_toman', current_invoice.total_toman - current_invoice.paid_toman
    );
  end if;

  if not has_invoice or current_invoice.status = 'voided' then
    new_invoice_number := 'BVF-' || to_char(now() at time zone 'Asia/Tehran', 'YY')
      || '-' || lpad(nextval('public.reservation_invoice_number_seq')::text, 7, '0');
    next_revision := 1;
    change_type := 'new';
    insert into public.reservation_invoices (
      reservation_id, invoice_number, revision, status, items, food_total_toman,
      deposit_toman, total_toman, paid_toman, receipt_data, receipt_mime,
      receipt_filename, receipt_sha256
    ) values (
      booking.id, new_invoice_number, next_revision, 'issued', normalized_items,
      food_total, deposit_value, total_value, paid_value, receipt_value,
      receipt_mime_value, receipt_filename_value,
      receipt_hash
    )
    on conflict (reservation_id) do update
      set invoice_number = excluded.invoice_number, revision = excluded.revision,
          status = excluded.status, items = excluded.items,
          food_total_toman = excluded.food_total_toman, deposit_toman = excluded.deposit_toman,
          total_toman = excluded.total_toman, paid_toman = excluded.paid_toman,
          receipt_data = excluded.receipt_data, receipt_mime = excluded.receipt_mime,
          receipt_filename = excluded.receipt_filename, receipt_sha256 = excluded.receipt_sha256,
          updated_at = now()
    returning id into invoice_id;
  else
    new_invoice_number := current_invoice.invoice_number;
    next_revision := current_invoice.revision + 1;
    change_type := 'amended';
    invoice_id := current_invoice.id;
    update public.reservation_invoices
    set revision = next_revision, status = 'issued', items = normalized_items,
        food_total_toman = food_total, deposit_toman = deposit_value,
        total_toman = total_value, paid_toman = paid_value,
        receipt_data = receipt_value,
        receipt_mime = receipt_mime_value,
        receipt_filename = receipt_filename_value,
        receipt_sha256 = receipt_hash, updated_at = now()
    where id = invoice_id;
  end if;

  event_payload := jsonb_build_object(
    'code', booking.public_code, 'name', booking.name, 'phone', booking.phone,
    'service_day', booking.service_day, 'start_minute', booking.start_minute,
    'invoice_number', new_invoice_number, 'revision', next_revision,
    'event_type', change_type, 'status', 'issued',
    'items', normalized_items, 'food_total_toman', food_total,
    'deposit_toman', deposit_value, 'total_toman', total_value,
    'paid_toman', paid_value, 'balance_toman', total_value - paid_value,
    'receipt_filename', receipt_filename_value,
    'receipt_mime', receipt_mime_value
  );
  insert into public.reservation_invoice_events (
    invoice_id, reservation_id, invoice_number, revision, event_type, payload,
    receipt_data, receipt_mime, receipt_filename
  ) values (
    invoice_id, booking.id, new_invoice_number, next_revision, change_type, event_payload,
    receipt_value, receipt_mime_value, receipt_filename_value
  );

  return jsonb_build_object(
    'invoice_number', new_invoice_number, 'revision', next_revision,
    'event_type', change_type, 'status', 'issued',
    'food_total_toman', food_total, 'deposit_toman', deposit_value,
    'total_toman', total_value, 'paid_toman', paid_value,
    'balance_toman', total_value - paid_value
  );
end;
$$;

create or replace function public.reservation_invoice_status(p_code text, p_phone text)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  booking public.reservations%rowtype;
  invoice public.reservation_invoices%rowtype;
  deadline timestamptz;
begin
  select * into booking from public.reservations
  where public_code = upper(p_code) and phone = regexp_replace(
    translate(btrim(p_phone), '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩', '01234567890123456789'),
    '[^0-9+]', '', 'g'
  ) and source = 'online';
  if not found then
    raise exception using message = 'رزروی با این شماره پیگیری و تلفن پیدا نشد', errcode = 'P0002';
  end if;
  select * into invoice from public.reservation_invoices where reservation_id = booking.id;
  if not found then
    deadline := ((booking.service_day + time '00:00') at time zone 'Asia/Tehran')
      + booking.start_minute * interval '1 minute' - interval '3 hours';
    return jsonb_build_object(
      'status', 'not_created', 'editable_until', deadline, 'editable', now() < deadline
    );
  end if;
  deadline := ((booking.service_day + time '00:00') at time zone 'Asia/Tehran')
    + booking.start_minute * interval '1 minute' - interval '3 hours';
  return jsonb_build_object(
    'invoice_number', invoice.invoice_number, 'revision', invoice.revision,
    'status', invoice.status, 'items', invoice.items,
    'food_total_toman', invoice.food_total_toman, 'deposit_toman', invoice.deposit_toman,
    'total_toman', invoice.total_toman, 'paid_toman', invoice.paid_toman,
    'balance_toman', invoice.total_toman - invoice.paid_toman,
    'receipt_filename', invoice.receipt_filename,
    'editable_until', deadline, 'editable', now() < deadline
  );
end;
$$;

create or replace function public.pending_reservation_invoice_events(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions
as $$
begin
  if p_token is null or not exists (
    select 1 from public.integration_credentials
    where singleton
      and token_hash = encode(digest(convert_to(p_token, 'UTF8'), 'sha256'), 'hex')
  ) then
    raise exception using message = 'اعتبار همگام‌سازی نامعتبر است', errcode = '28000';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'event_id', e.id, 'invoice_number', e.invoice_number,
      'revision', e.revision, 'event_type', e.event_type,
      'created_at', e.created_at, 'payload', e.payload
    ) order by e.id)
    from (
      select * from public.reservation_invoice_events
      where acknowledged_at is null order by id limit 100
    ) e
  ), '[]'::jsonb);
end;
$$;

create or replace function public.reservation_invoice_event_receipt(p_token text, p_event_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions
as $$
declare
  receipt public.reservation_invoice_events%rowtype;
begin
  if p_token is null or not exists (
    select 1 from public.integration_credentials
    where singleton
      and token_hash = encode(digest(convert_to(p_token, 'UTF8'), 'sha256'), 'hex')
  ) then
    raise exception using message = 'اعتبار همگام‌سازی نامعتبر است', errcode = '28000';
  end if;
  select * into receipt from public.reservation_invoice_events where id = p_event_id;
  if not found then
    raise exception using message = 'رویداد فاکتور پیدا نشد', errcode = 'P0002';
  end if;
  return jsonb_build_object(
    'filename', receipt.receipt_filename, 'mime', receipt.receipt_mime,
    'base64', case when receipt.receipt_data is null then null else encode(receipt.receipt_data, 'base64') end
  );
end;
$$;

create or replace function public.acknowledge_reservation_invoice_event(p_token text, p_event_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions
as $$
begin
  if p_token is null or not exists (
    select 1 from public.integration_credentials
    where singleton
      and token_hash = encode(digest(convert_to(p_token, 'UTF8'), 'sha256'), 'hex')
  ) then
    raise exception using message = 'اعتبار همگام‌سازی نامعتبر است', errcode = '28000';
  end if;
  update public.reservation_invoice_events
  set acknowledged_at = now()
  where id = p_event_id and acknowledged_at is null;
  if not found then
    raise exception using message = 'رویداد فاکتور قبلاً دریافت شده یا پیدا نشد', errcode = 'P0002';
  end if;
  return jsonb_build_object('event_id', p_event_id, 'acknowledged', true);
end;
$$;

revoke all on function public.save_reservation_invoice(text, text, jsonb, bigint, text, text, text, text)
  from public;
grant execute on function public.save_reservation_invoice(text, text, jsonb, bigint, text, text, text, text)
  to anon, authenticated;
revoke all on function public.reservation_invoice_status(text, text) from public;
grant execute on function public.reservation_invoice_status(text, text) to anon, authenticated;
revoke all on function public.pending_reservation_invoice_events(text) from public;
grant execute on function public.pending_reservation_invoice_events(text) to anon, authenticated;
revoke all on function public.reservation_invoice_event_receipt(text, bigint) from public;
grant execute on function public.reservation_invoice_event_receipt(text, bigint) to anon, authenticated;
revoke all on function public.acknowledge_reservation_invoice_event(text, bigint) from public;
grant execute on function public.acknowledge_reservation_invoice_event(text, bigint) to anon, authenticated;

-- توضیحات قابل‌ویرایش منو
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

-- سفارش حضوری، فاکتور اولیه، و شماره پیگیری مشتری
create or replace function public.reservation_status(p_code text, p_phone text)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  booking public.reservations%rowtype;
  clean_phone text := regexp_replace(
    translate(btrim(p_phone), '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩', '01234567890123456789'),
    '[^0-9+]', '', 'g'
  );
  is_onsite boolean;
begin
  if p_code !~* '^BV-[0-9A-F]{10}$' then
    raise exception using message = 'شماره پیگیری یا تلفن درست نیست', errcode = '22023';
  end if;
  select * into booking from public.reservations
  where public_code = upper(p_code) and phone = clean_phone
    and (source = 'online' or (source = 'staff' and source_id like 'staff:walkin-%'));
  if not found then
    raise exception using message = 'رزروی با این شماره پیگیری و تلفن پیدا نشد', errcode = 'P0002';
  end if;
  is_onsite := coalesce(booking.source = 'staff' and booking.source_id like 'staff:walkin-%', false);
  return jsonb_build_object(
    'code', booking.public_code, 'name', booking.name,
    'day', booking.service_day, 'start_minute', booking.start_minute,
    'duration_minutes', booking.duration_minutes, 'guests', booking.guests,
    'table_no', booking.table_no, 'status', booking.status,
    'source', booking.source, 'onsite', is_onsite,
    'items', case when is_onsite then coalesce((
      select invoice.items from public.reservation_invoices invoice
      where invoice.reservation_id = booking.id
    ), '[]'::jsonb) else '[]'::jsonb end,
    'required_deposit', booking.required_deposit,
    'payment_info', case when booking.status in ('reserved', 'busy', 'settled')
      then coalesce((select payment_info from public.restaurant_settings where singleton), '')
      else '' end
  );
end;
$$;

create or replace function public.create_onsite_order(p_name text, p_phone text, p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions
as $$
declare
  booking_id bigint;
  booking_code text;
  invoice_id bigint;
  clean_name text := btrim(p_name);
  clean_phone text := regexp_replace(
    translate(btrim(p_phone), '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩', '01234567890123456789'),
    '[^0-9+]', '', 'g'
  );
  local_now timestamp := now() at time zone 'Asia/Tehran';
  local_day date;
  start_value integer;
  duration_value integer;
  normalized_items jsonb;
  food_total bigint;
  daily_orders integer;
  order_line record;
  new_invoice_number text;
  event_payload jsonb;
begin
  if clean_name is null or char_length(clean_name) not between 2 and 80 then
    raise exception using message = 'نام را به‌درستی وارد کنید', errcode = '22023';
  end if;
  if clean_phone is null or clean_phone !~ '^[+]?[0-9]{8,15}$' then
    raise exception using message = 'شماره تماس را به‌درستی وارد کنید', errcode = '22023';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array'
     or jsonb_array_length(p_items) not between 1 and 80 then
    raise exception using message = 'برای سفارش حضوری دست‌کم یک قلم از منو انتخاب کنید', errcode = '22023';
  end if;
  for order_line in
    select * from jsonb_to_recordset(p_items)
      as x(name text, category text, quantity integer, unit_price_toman bigint)
  loop
    if order_line.name is null or char_length(btrim(order_line.name)) not between 1 and 100
       or order_line.category is null or char_length(btrim(order_line.category)) not between 1 and 80
       or order_line.quantity is null or order_line.quantity not between 1 and 20
       or order_line.unit_price_toman is null
       or order_line.unit_price_toman not between 1 and 100000000
       or not exists (
         select 1 from public.reservation_menu_catalog item
         where item.item_name = btrim(order_line.name)
           and item.category = btrim(order_line.category)
           and item.unit_price_toman = order_line.unit_price_toman
       ) then
      raise exception using message = 'یکی از اقلام سفارش معتبر نیست', errcode = '22023';
    end if;
  end loop;
  select coalesce(jsonb_agg(jsonb_build_object(
      'name', btrim(x.name), 'category', btrim(x.category),
      'quantity', x.quantity, 'unit_price_toman', x.unit_price_toman,
      'line_total_toman', x.quantity::bigint * x.unit_price_toman
    ) order by x.ordinality), '[]'::jsonb),
    coalesce(sum(x.quantity::bigint * x.unit_price_toman), 0)
  into normalized_items, food_total
  from jsonb_to_recordset(p_items) with ordinality
    as x(name text, category text, quantity integer, unit_price_toman bigint, ordinality bigint);
  if food_total > 100000000000 then
    raise exception using message = 'مبلغ سفارش بیش از حد مجاز است', errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(7110900123456789);
  local_day := local_now::date;
  select count(*) into daily_orders
  from public.reservations
  where source = 'staff' and source_id like 'staff:walkin-%'
    and service_day = local_day and phone = clean_phone;
  if daily_orders >= 3 then
    raise exception using message = 'برای این شماره، سقف سه سفارش حضوری در روز تکمیل شده است', errcode = '22023';
  end if;
  start_value := extract(hour from local_now)::integer * 60
    + extract(minute from local_now)::integer;
  duration_value := 1440 - start_value;
  insert into public.reservations
    (table_no, service_day, start_minute, duration_minutes, name, phone,
     guests, required_deposit, status, active, source, source_id)
  values
    (null, local_day, start_value, duration_value, clean_name, clean_phone,
     1, 0, 'busy', true, 'staff',
     'staff:walkin-' || upper(encode(extensions.gen_random_bytes(5), 'hex')))
  returning id, public_code into booking_id, booking_code;

  new_invoice_number := 'BVF-' || to_char(local_now, 'YY')
    || '-' || lpad(nextval('public.reservation_invoice_number_seq')::text, 7, '0');
  insert into public.reservation_invoices (
    reservation_id, invoice_number, revision, status, items, food_total_toman,
    deposit_toman, total_toman, paid_toman
  ) values (booking_id, new_invoice_number, 1, 'issued', normalized_items, food_total, 0, food_total, 0)
  returning id into invoice_id;
  event_payload := jsonb_build_object(
    'code', booking_code, 'name', clean_name, 'phone', clean_phone,
    'order_type', 'onsite',
    'service_day', local_day, 'start_minute', start_value,
    'invoice_number', new_invoice_number, 'revision', 1, 'event_type', 'new',
    'status', 'issued', 'items', normalized_items, 'food_total_toman', food_total,
    'deposit_toman', 0, 'total_toman', food_total, 'paid_toman', 0,
    'balance_toman', food_total
  );
  insert into public.reservation_invoice_events (
    invoice_id, reservation_id, invoice_number, revision, event_type, payload
  ) values (invoice_id, booking_id, new_invoice_number, 1, 'new', event_payload);
  return jsonb_build_object(
    'code', booking_code, 'status', 'busy', 'source', 'staff', 'onsite', true,
    'name', clean_name, 'day', local_day, 'start_minute', start_value,
    'duration_minutes', duration_value, 'guests', 1, 'table_no', null,
    'required_deposit', 0, 'items', normalized_items, 'invoice_number', new_invoice_number
  );
end;
$$;

revoke all on function public.create_onsite_order(text, text, jsonb) from public;
grant execute on function public.create_onsite_order(text, text, jsonb) to anon, authenticated;
revoke all on function public.reservation_status(text, text) from public;
grant execute on function public.reservation_status(text, text) to anon, authenticated;

commit;
