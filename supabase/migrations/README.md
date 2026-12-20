# Updating an existing Beverly Supabase project

The project already has the initial schema from `supabase/schema.sql`. To enable
manager-approved reservations, run `20261218_reservation_approval.sql` once in
the Supabase SQL Editor.

For an existing project, `supabase/install_existing_project.sql` combines the
approval, invoice, and menu-description migrations into one SQL Editor script.
It assumes the initial schema has already been installed.

For a brand-new empty Supabase project, run only
`supabase/install_fresh_project.sql`. It includes the initial schema followed
by all current migrations. Do not run that fresh installer over a database
that contains data.

The customer page then queues requests even while the restaurant computer is
offline. The desktop app must be running to sync current tables, show requests
to the manager, and send optional Telegram notifications. The manager approves
or rejects each request from the desktop app.

The initial deposit is 500,000 toman per reservation. In the desktop app, open
**درخواست‌های آنلاین** to change the deposit and payment instructions for future
requests, or to configure the Telegram bot token and manager chat ID locally.
Bot credentials are stored in the desktop app's local database, never on the
public website.

## Order invoices and receipts

After applying `20261218_reservation_invoices.sql` in the Supabase SQL Editor,
customers can check menu items, set quantities, attach a receipt (up to 2 MiB),
and save an invoice for an approved reservation. The database assigns the
invoice number, recalculates totals from its menu-price catalog, keeps each
revision, and enforces the three-hour edit deadline. The receipt is stored in
the private database tables, not in public Storage. A later edit without a new
receipt keeps the existing receipt. Voiding preserves the invoice history and
creates a separate void event.

The desktop manager `Beverly_13.pyw` synchronizes with
`sync_restaurant_v2` and polls
`POST /rest/v1/rpc/pending_reservation_invoice_events` with the existing
integration token. Managers can inspect reservation invoice events, download
receipts, and acknowledge receipt from **رزرو و فاکتور آنلاین**. Opening or
refreshing the inbox forces an immediate sync and displays connection errors.
Pending reservations appear on the floor only after manager approval.
Acknowledged invoice events remain in the database history.

The repository also includes `manager.html`, a browser fallback console for
the invoice event queue. Open
`https://<github-pages-host>/menu/manager.html`, enter the existing integration
token once, allow browser notifications, and keep the tab open. The token is
stored only in that tab's sessionStorage. It is never written into the page or
GitHub repository.

The event's `balance_toman` is signed: a positive value is the amount still
owed by the customer; a negative value is the amount the restaurant may owe
back after checking the receipt. Treat customer-entered payments as unverified
until a manager checks the attached receipt.

If menu prices change, update the seeded `reservation_menu_catalog` prices in
the database migration as well as `menu-data.js`; invoice totals are validated
against the database catalog.

## Customer-facing menu descriptions

Run `20261220_menu_descriptions.sql` once in the Supabase SQL Editor. On the
hosted site, open `manager.html`, enter the existing integration token, and
select **مدیریت توضیحات منو**. Choose a category and product, then save up to
500 characters of description. The public menu reads saved descriptions from
Supabase; an empty saved description hides the product description. The
manager page uses the existing token only for writes, and the database does
not expose direct table access.
