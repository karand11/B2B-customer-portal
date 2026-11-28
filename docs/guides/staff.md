# Staff guide

Staff and admins work in the back office (menu "Admin"). Admins can do everything staff can, plus users, companies and the audit log.

## Orders
- **Orders** shows every company's orders. Filter by status, company, date; search by order number or PO reference.
- Move an order through its statuses with the status buttons. Each change is recorded with who and when.
- **Invoice** on an order issues the invoice (numbers are gap-free and cannot be reused). A company without a billing address shows a "Billing missing" badge: add it first.

## Quotes
1. A customer request arrives (a mail goes to the quotes mailbox). Open it, read the note and attachments (files download as attachments; open CSV files with care: spreadsheet programs run formulas).
2. Enter the prices per line and a validity date, then **Send**. The customer is emailed and can accept or decline.
3. Use the internal note for anything the customer must not see. Staff may delete attachments of a quote only when really necessary: it is audited.

## Invoices
Open an invoice to download the PDF, **Mark paid** (optionally with the payment date) or **Void** (with a reason). Overdue status updates automatically each hour.

## Products and import
- **Products**: create or edit parts; deactivate instead of deleting. Prices are stored in cents and shown in the currency.
- **Import**: upload a CSV, review the **preview** (errors are listed per row), then **Apply**. Nothing changes until you apply; previews expire after an hour.

## Companies and users (admin)
- **Companies**: name, billing address, VAT details. **Users**: invite customers (they get an email), change roles, deactivate (ends their sessions at once).
- The last active admin cannot be deactivated or demoted.

## Audit log (admin)
Shows who did what and when (orders, quotes, invoices, users, imports). Filter by action, company, user and dates. Entries cannot be edited or deleted.

## When something looks wrong
Note the **Reference** shown on the error screen and the time; the technical team finds the log line from it.
