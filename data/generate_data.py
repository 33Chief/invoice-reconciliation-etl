"""Generate synthetic accounts-payable data (standard library only).

Creates two half-year batches of invoice and bank exports. They are messy on
purpose, and contain planted payment errors plus "traps": normal activity that
looks like an error. tests/answer_key.csv records the errors, so the SQL can
be graded. The pipeline itself never reads the answer key.

Usage: python3 data/generate_data.py
"""
import csv
import random
from collections import defaultdict
from datetime import date, timedelta
from pathlib import Path

random.seed(7)
ROOT = Path(__file__).resolve().parent.parent
SNAPSHOT, H2 = date(2025, 12, 31), date(2025, 7, 1)
N_VENDORS, N_ORDERS = 300, 12_000

FIRST = ["Summit", "Harbor", "Pioneer", "Cedar", "Granite", "Liberty", "Northgate", "Riverside", "Keystone",
         "Beacon", "Sterling", "Prairie", "Lakeview", "Evergreen", "Redwood", "Atlas", "Horizon", "Falcon", "Maple", "Union"]
SECOND = ["Office Supply", "Logistics", "Facilities", "Printing", "Electrical", "Packaging", "Staffing", "Janitorial",
          "IT Services", "Freight", "Medical Supply", "Consulting", "Catering", "Equipment", "Security"]
SUFFIX = ["LLC", "Inc", "Corp", "Co"]


def write(path, header, rows):
    (ROOT / path).parent.mkdir(exist_ok=True)
    with open(ROOT / path, "w", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(header)
        w.writerows(rows)
    print(f"{path}: {len(rows):,} rows")


def messy_date(d):
    return d.strftime(random.choices(["%Y-%m-%d", "%m/%d/%Y"], [70, 30])[0])


def messy_amount(a):
    return random.choices([f"{a:.2f}", f"${a:,.2f}", f" {a:,.2f} "], [70, 20, 10])[0]


def messy_number(n):
    return random.choices([f"INV-{n}", f"inv-{n}", f"INV {n}", f"INV{n} "], [80, 7, 7, 6])[0]


# ---- Vendors -------------------------------------------------------------
names = random.sample([f"{a} {b}" for a in FIRST for b in SECOND], N_VENDORS)
vendors = {f"V{i:04d}": (n, random.choice(SUFFIX), random.choice([15, 30, 30, 45]))
           for i, n in enumerate(names, 1)}
risky = set(random.sample(list(vendors), 15))  # errors cluster in a few vendors
used = defaultdict(set)


def new_number(vendor):
    while True:
        n = f"{random.randrange(1000, 60000):06d}"
        if n not in used[vendor]:
            used[vendor].add(n)
            return n


# ---- Orders, invoices, payments -------------------------------------------
orders, invoices, payments = [], [], []


def add_invoice(vendor, po, day, amount, issue="", **kw):
    inv = dict(vendor=vendor, number=new_number(vendor), po=po, date=day,
               due=day + timedelta(days=vendors[vendor][2]), amount=round(amount, 2), issue=issue, **kw)
    invoices.append(inv)
    return inv


def pay(inv, amount, day, method, reference=True):
    if day <= SNAPSHOT:
        payments.append(dict(inv=inv, vendor=inv["vendor"], number=inv["number"], amount=round(amount, 2),
                             date=day, method=method, reference=reference))


ISSUES = ["duplicate_payment", "overpaid", "short_paid", "never_paid", "duplicate_invoice", "over_po"]
for i in range(1, N_ORDERS + 1):
    vendor = random.choice(list(vendors))
    po = f"PO{i:06d}"
    day = date(2025, 1, 1) + timedelta(days=random.randrange(360))
    amount = round(min(60_000, max(40, random.lognormvariate(7.5, 1.05))), 2)
    method = random.choices(["ACH", "Check", "Card"], [65, 25, 10])[0]
    boost = 5 if vendor in risky else 1
    rates = [(0.024 if method == "Check" else 0.005) * boost, 0.006 * boost, 0.012, 0.014, 0.004 * boost, 0.010 * boost]
    issue = random.choices(ISSUES + [""], rates + [1 - sum(rates)])[0]
    orders.append((po, vendor, day - timedelta(days=random.randint(3, 25)), amount))

    billed = amount * random.uniform(1.05, 1.25) if issue == "over_po" else amount
    inv = add_invoice(vendor, po, day, billed, issue)
    paid_on = inv["due"] + timedelta(days=random.randint(-8, 6))

    if issue == "duplicate_payment":
        pay(inv, billed, paid_on, method)
        pay(inv, billed, paid_on + timedelta(days=random.randint(2, 28)), method)
    elif issue == "overpaid":
        pay(inv, billed * random.uniform(1.05, 1.30), paid_on, method)
    elif issue == "short_paid":
        pay(inv, billed * random.uniform(0.60, 0.95), paid_on, method)
    elif issue == "never_paid":
        pass
    elif issue == "duplicate_invoice":
        inv["issue"] = ""
        pay(inv, billed, paid_on, method)
        again = day + timedelta(days=random.randint(5, 30))
        if again <= SNAPSHOT:
            copy = add_invoice(vendor, po, again, billed, issue)
            pay(copy, billed, copy["due"] + timedelta(days=random.randint(-8, 6)), method)
    else:
        r = random.random()
        if issue == "" and r < 0.03:  # trap: a legitimate installment plan
            part = round(billed * random.uniform(0.3, 0.7), 2)
            pay(inv, part, paid_on, method)
            pay(inv, billed - part, paid_on + timedelta(days=random.randint(5, 20)), method)
        elif issue == "" and r < 0.04:  # trap: one order billed in two equal halves
            orders[-1] = (*orders[-1][:3], amount * 2)
            pay(inv, billed, paid_on, method)
            second = day + timedelta(days=random.randint(5, 30))
            if second <= SNAPSHOT:
                half = add_invoice(vendor, po, second, billed)
                pay(half, billed, half["due"], method)
        elif issue == "" and r < 0.08:  # bank memo has no invoice reference
            pay(inv, billed, paid_on, method, reference=False)
        else:
            pay(inv, billed, paid_on, method)
            if issue == "" and r < 0.0835:
                inv["reject"] = random.choice(["amount", "date", "vendor"])
            elif issue == "" and r < 0.087 and day < H2:
                inv["amended"] = True  # wrong amount in batch 1, corrected in batch 2

# ---- Answer key ------------------------------------------------------------
paid = defaultdict(list)
for p in payments:
    paid[(p["vendor"], p["number"])].append(p["amount"])
key = []
for inv in invoices:
    if inv.get("reject"):
        continue
    k, amounts = (inv["vendor"], inv["number"]), paid[(inv["vendor"], inv["number"])]
    total = round(sum(amounts), 2)
    if inv["issue"] in ("duplicate_invoice", "over_po"):
        key.append((*k, inv["issue"]))
    if len(amounts) == 2 and amounts[0] == amounts[1] == inv["amount"]:
        key.append((*k, "duplicate_payment"))
    elif total > inv["amount"] + 1:
        key.append((*k, "overpaid"))
    elif 0 < total < inv["amount"] - 1:
        key.append((*k, "short_paid"))
    elif total == 0 and inv["due"] < SNAPSHOT:
        key.append((*k, "unpaid_overdue"))

# ---- Export files ------------------------------------------------------------
inv_files, pay_files = {1: [], 2: []}, {1: [], 2: []}
for inv in invoices:
    batch = 1 if inv["date"] < H2 else 2
    amount = inv["amount"] * 1.10 if inv.get("amended") else inv["amount"]
    row = [inv["vendor"] if random.random() > 0.05 else f" {inv['vendor'].lower()} ", messy_number(inv["number"]),
           inv["po"], messy_date(inv["date"]), messy_date(inv["due"]), messy_amount(amount)]
    if inv.get("reject") == "amount":
        row[5] = random.choice(["", "N/A", "TBD"])
    elif inv.get("reject") == "date":
        row[3] = random.choice(["", "2025-13-45", "02/30/2025"])
    elif inv.get("reject") == "vendor":
        row[0] = "V9999"
    inv_files[batch].append(row)
    if random.random() < 0.01:  # same row exported twice
        inv_files[batch].append(row)
    if inv.get("amended"):
        inv_files[2].append([*row[:5], messy_amount(inv["amount"])])

for i in range(45):  # payments with no invoice behind them
    v = random.choice(list(vendors))
    payments.append(dict(vendor=v, number=f"{random.randrange(70000, 99999):06d}", reference=True, method="ACH",
                         amount=round(random.uniform(150, 6000), 2), date=date(2025, 1, 20) + timedelta(days=i * 7)))
payments.sort(key=lambda p: p["date"])
for i, p in enumerate(payments, 1):
    name, suffix, _ = vendors[p["vendor"]]
    payee = random.choice([f"{name} {suffix}", f"{name}, {suffix}.", f"{name} {suffix}".upper(), f"{name}  {suffix}"])
    memo = random.choice(["Payment {}", "{}", "VENDOR PMT REF {}", "Inv pmt - {}"]).format(messy_number(p["number"]))
    if not p["reference"]:
        memo = random.choice(["Vendor payment", "", "AP RUN"])
    amount = random.choices([f"-{p['amount']:.2f}", f"({p['amount']:,.2f})"], [70, 30])[0]
    row = [f"TXN{i:07d}", messy_date(p["date"]), payee, p["method"], amount, memo]
    batch = 1 if p["date"] < H2 else 2
    pay_files[batch].append(row)
    if random.random() < 0.01:  # trap: same bank transaction exported twice
        pay_files[batch].append(row)
for m in range(1, 13):  # bank fees are not vendor payments
    pay_files[1 if m < 7 else 2].append(
        [f"FEE{m:07d}", f"2025-{m:02d}-28", "MONTHLY SERVICE FEE", "Bank", "-35.00", "Account fee"])

write("data/vendors.csv", ["vendor_id", "vendor_name", "terms_days"],
      [(v, f"{n}, {s}", t) for v, (n, s, t) in vendors.items()])
write("data/purchase_orders.csv", ["po_number", "vendor_id", "order_date", "po_amount"],
      [(a, b, c, f"{d:.2f}") for a, b, c, d in orders])
for b in (1, 2):
    random.shuffle(inv_files[b])
    write(f"data/invoices_2025_H{b}.csv",
          ["vendor_id", "invoice_number", "po_number", "invoice_date", "due_date", "amount"], inv_files[b])
    write(f"data/bank_payments_2025_H{b}.csv",
          ["bank_txn_id", "payment_date", "payee", "method", "amount", "memo"], pay_files[b])
write("tests/answer_key.csv", ["vendor_id", "invoice_no", "issue"], [(v, f"INV{n}", i) for v, n, i in key])
