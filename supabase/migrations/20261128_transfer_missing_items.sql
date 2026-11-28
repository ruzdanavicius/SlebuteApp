-- Applied to production 2026-11-28.
-- 1) Transfer lines now carry the product's main code (base_barcode) so the
--    scan-in window can show it.
-- 2) "Nėra" (not here): the receiving shop (or an admin) removes a line, or
--    part of it, that physically did not arrive. Every such report lands in
--    one log table, transfer_missing_items.

create table if not exists public.transfer_missing_items (
  id bigserial primary key,
  request_id bigint not null references public.stock_requests(id),
  request_number text not null,
  variant_id bigint not null references public.product_variants(id),
  quantity int not null check (quantity > 0),
  source_location_id bigint not null references public.stores(id),
  target_location_id bigint not null references public.stores(id),
  reported_by uuid,
  reported_at timestamptz not null default now()
);
alter table public.transfer_missing_items enable row level security;
drop policy if exists transfer_missing_select on public.transfer_missing_items;
create policy transfer_missing_select on public.transfer_missing_items for select to authenticated
  using (is_admin() or target_location_id = my_store_id() or source_location_id = my_store_id());
create index if not exists transfer_missing_items_reported_at on public.transfer_missing_items (reported_at desc);

create or replace function public.rpc_mark_transfer_line_missing(p_request_id bigint, p_variant_id bigint, p_quantity int)
returns jsonb
language plpgsql security definer set search_path to 'public'
as $$
declare
  v_req record; v_line record; v_role text; v_my_store bigint; v_active boolean;
  v_src_virtual boolean; v_left int;
begin
  select role, store_id, is_active into v_role, v_my_store, v_active from profiles where id = auth.uid();
  if auth.uid() is null or not coalesce(v_active, false) then raise exception 'Not authorized.'; end if;

  select * into v_req from stock_requests where id = p_request_id for update;
  if v_req.id is null then raise exception 'Request not found.'; end if;
  if v_req.request_type <> 'STORE_TRANSFER' or v_req.status <> 'IN_TRANSIT' then
    raise exception '% is not arriving (status %).', v_req.request_number, v_req.status;
  end if;
  if v_role is distinct from 'admin' and v_req.target_location_id is distinct from v_my_store then
    raise exception 'Only the receiving store can report missing items on %.', v_req.request_number;
  end if;

  select * into v_line from stock_request_items where request_id = p_request_id and variant_id = p_variant_id order by id limit 1 for update;
  if v_line.id is null then raise exception 'Item is not on %.', v_req.request_number; end if;
  if p_quantity is null or p_quantity < 1 or p_quantity > v_line.quantity then
    raise exception 'Quantity must be between 1 and %.', v_line.quantity;
  end if;

  insert into transfer_missing_items (request_id, request_number, variant_id, quantity, source_location_id, target_location_id, reported_by)
    values (v_req.id, v_req.request_number, p_variant_id, p_quantity, v_req.source_location_id, v_req.target_location_id, auth.uid());

  if p_quantity = v_line.quantity then
    delete from stock_request_items where id = v_line.id;
  else
    update stock_request_items set quantity = quantity - p_quantity where id = v_line.id;
  end if;

  -- Nothing left on the transfer: close it as cancelled (no stock moves; the
  -- source already gave the units up when the transfer was shipped).
  select count(*) into v_left from stock_request_items where request_id = p_request_id;
  if v_left = 0 then
    update stock_requests set status = 'CANCELLED', resolved_at = now(),
      notes = coalesce(notes || ' ', '') || '[Visos prekės pažymėtos „Nėra“]' where id = p_request_id;
  end if;

  return jsonb_build_object('request_id', p_request_id, 'lines_left', v_left,
    'status', case when v_left = 0 then 'CANCELLED' else v_req.status end);
end $$;
revoke all on function public.rpc_mark_transfer_line_missing(bigint, bigint, int) from public, anon;
grant execute on function public.rpc_mark_transfer_line_missing(bigint, bigint, int) to authenticated;

create or replace function public.rpc_get_transfer_missing_log(p_days int default 60)
returns jsonb
language sql stable security definer set search_path to 'public'
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'reported_at', m.reported_at, 'request_number', m.request_number, 'quantity', m.quantity,
      'code', p.base_barcode, 'name', p.name, 'color', pc.color_name, 'size', pv.size, 'sku', pv.sku,
      'source', s.name, 'target', t.name, 'reported_by', u.email
    ) order by m.reported_at desc), '[]'::jsonb)
  from transfer_missing_items m
  join product_variants pv on pv.id = m.variant_id
  join product_colors pc on pc.id = pv.color_id
  join products p on p.id = pc.product_id
  join stores s on s.id = m.source_location_id
  join stores t on t.id = m.target_location_id
  left join auth.users u on u.id = m.reported_by
  where auth.uid() is not null
    and m.reported_at > now() - make_interval(days => greatest(1, least(coalesce(p_days, 60), 366)))
    and (is_admin() or m.target_location_id = my_store_id() or m.source_location_id = my_store_id());
$$;
revoke all on function public.rpc_get_transfer_missing_log(int) from public, anon;
grant execute on function public.rpc_get_transfer_missing_log(int) to authenticated;

-- Same as before, plus products.base_barcode on each line.
create or replace function public.rpc_get_stock_requests()
returns jsonb
language plpgsql security definer set search_path to 'public'
as $function$
declare
  v_result jsonb;
begin
  if auth.uid() is null then
    raise exception 'Not authenticated.';
  end if;

  select coalesce(jsonb_agg(row_to_json(t) order by t.created_at desc), '[]'::jsonb)
    into v_result
  from (
    select
      sr.id, sr.request_number, sr.request_type, sr.status,
      sr.customer_name, sr.customer_phone, sr.notes,
      sr.created_at, sr.resolved_at, sr.expires_at,
      jsonb_build_object('id', src.id, 'name', src.name) as source,
      jsonb_build_object('id', tgt.id, 'name', tgt.name) as target,
      coalesce(items.items, '[]'::jsonb) as stock_request_items
    from stock_requests sr
    join stores src on src.id = sr.source_location_id
    join stores tgt on tgt.id = sr.target_location_id
    left join lateral (
      select jsonb_agg(jsonb_build_object(
        'quantity', sri.quantity,
        'product_variants', jsonb_build_object(
          'id', pv.id, 'size', pv.size, 'sku', pv.sku, 'price', pv.price,
          'product_colors', jsonb_build_object(
            'color_name', pc.color_name,
            'color_hex', pc.color_hex,
            'products', jsonb_build_object('name', p.name, 'image_url', p.image_url, 'base_barcode', p.base_barcode)
          )
        )
      ) order by p.base_barcode, pv.size) as items
      from stock_request_items sri
      join product_variants pv on pv.id = sri.variant_id
      join product_colors pc on pc.id = pv.color_id
      join products p on p.id = pc.product_id
      where sri.request_id = sr.id
    ) items on true
    where is_admin()
       or sr.source_location_id = my_store_id()
       or sr.target_location_id = my_store_id()
    order by sr.created_at desc
    limit 200
  ) t;

  return v_result;
end $function$;
