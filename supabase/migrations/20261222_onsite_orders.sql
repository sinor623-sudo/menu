begin;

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
  if p_code is null or p_code !~* '^BV-[0-9A-F]{10}$' then
    raise exception using message = 'شماره پیگیری یا تلفن درست نیست', errcode = '22023';
  end if;
  select * into booking
  from public.reservations
  where public_code = upper(p_code) and phone = clean_phone
    and (source = 'online' or (source = 'staff' and source_id like 'staff:walkin-%'));
  if not found then
    raise exception using message = 'رزروی با این شماره پیگیری و تلفن پیدا نشد', errcode = 'P0002';
  end if;
  is_onsite := coalesce(booking.source = 'staff' and booking.source_id like 'staff:walkin-%', false);
  return jsonb_build_object(
    'code', booking.public_code,
    'name', booking.name,
    'day', booking.service_day,
    'start_minute', booking.start_minute,
    'duration_minutes', booking.duration_minutes,
    'guests', booking.guests,
    'table_no', booking.table_no,
    'status', booking.status,
    'source', booking.source,
    'onsite', is_onsite,
    'items', case when is_onsite then coalesce((
      select invoice.items from public.reservation_invoices invoice
      where invoice.reservation_id = booking.id
    ), '[]'::jsonb) else '[]'::jsonb end,
    'required_deposit', booking.required_deposit,
    'payment_info', case when not is_onsite and booking.status in ('reserved', 'busy', 'settled')
      then coalesce((select payment_info from public.restaurant_settings where singleton), '')
      else '' end
  );
end;
$$;

create or replace function public.create_onsite_order(
  p_name text,
  p_phone text,
  p_items jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, extensions
as $$
declare
  booking_id bigint;
  booking_code text;
  clean_name text := btrim(p_name);
  clean_phone text := regexp_replace(
    translate(btrim(p_phone), '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩', '01234567890123456789'),
    '[^0-9+]', '', 'g'
  );
  local_now timestamp := now() at time zone 'Asia/Tehran';
  local_day date;
  start_value integer;
  duration_value integer;
  invoice_id bigint;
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
     1, 0, 'busy', true, 'staff', 'staff:walkin-' || upper(encode(extensions.gen_random_bytes(5), 'hex')))
  returning id, public_code into booking_id, booking_code;

  new_invoice_number := 'BVF-' || to_char(local_now, 'YY')
    || '-' || lpad(nextval('public.reservation_invoice_number_seq')::text, 7, '0');
  insert into public.reservation_invoices (
    reservation_id, invoice_number, revision, status, items, food_total_toman,
    deposit_toman, total_toman, paid_toman
  ) values (
    booking_id, new_invoice_number, 1, 'issued', normalized_items,
    food_total, 0, food_total, 0
  ) returning id into invoice_id;

  event_payload := jsonb_build_object(
    'code', booking_code, 'name', clean_name, 'phone', clean_phone,
    'order_type', 'onsite',
    'service_day', local_day, 'start_minute', start_value,
    'invoice_number', new_invoice_number, 'revision', 1,
    'event_type', 'new', 'status', 'issued',
    'items', normalized_items, 'food_total_toman', food_total,
    'deposit_toman', 0, 'total_toman', food_total,
    'paid_toman', 0, 'balance_toman', food_total
  );
  insert into public.reservation_invoice_events (
    invoice_id, reservation_id, invoice_number, revision, event_type, payload
  ) values (
    invoice_id, booking_id,
    new_invoice_number, 1, 'new', event_payload
  );

  return jsonb_build_object(
    'code', booking_code, 'status', 'busy', 'source', 'staff', 'onsite', true,
    'name', clean_name, 'day', local_day, 'start_minute', start_value,
    'duration_minutes', duration_value, 'guests', 1, 'table_no', null,
    'required_deposit', 0, 'items', normalized_items,
    'invoice_number', new_invoice_number
  );
end;
$$;

revoke all on function public.create_onsite_order(text, text, jsonb) from public;
grant execute on function public.create_onsite_order(text, text, jsonb) to anon, authenticated;
revoke all on function public.reservation_status(text, text) from public;
grant execute on function public.reservation_status(text, text) to anon, authenticated;

commit;
