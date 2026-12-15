"""Ойлик ҳисобот: Supabase'дан ўқиб, Telegram'га хабар + Excel (нусха) юборади.
Ўқиш учун алоҳида «бошлиқ» ролидаги фойдаланувчи ишлатилади (ёзиш ҳуқуқи йўқ)."""
import os, sys, datetime, requests
from openpyxl import Workbook
from openpyxl.styles import Font

U = os.environ["SUPABASE_URL"].rstrip("/"); K = os.environ["SUPABASE_KEY"]
MN = ["Январ","Феврал","Март","Апрел","Май","Июн","Июл","Август","Сентябр","Октябр","Ноябр","Декабр"]

def month_start():
    m = (os.environ.get("MONTH") or "").strip()
    if m:
        y, mo = map(int, m.split("-")[:2]); return datetime.date(y, mo, 1)
    t = datetime.date.today().replace(day=1); return (t - datetime.timedelta(days=1)).replace(day=1)

def nxt(d): return (d.replace(day=28) + datetime.timedelta(days=4)).replace(day=1)
def f(n): return f"{round(float(n or 0)):,}".replace(",", " ")

def login():
    r = requests.post(f"{U}/auth/v1/token?grant_type=password", headers={"apikey": K},
                      json={"email": os.environ["BOT_EMAIL"], "password": os.environ["BOT_PASSWORD"]}, timeout=30)
    r.raise_for_status(); return r.json()["access_token"]

def main():
    d0 = month_start(); d1 = nxt(d0); tok = login()
    H = {"apikey": K, "Authorization": "Bearer " + tok}
    def get(t, **q):
        r = requests.get(f"{U}/rest/v1/{t}", headers=H, params=q, timeout=30); r.raise_for_status(); return r.json()
    rp = requests.post(f"{U}/rest/v1/rpc/monthly_report", headers=H, json={"p_month": d0.isoformat()}, timeout=30)
    rp.raise_for_status(); rp = rp.json()
    rd = [x for x in get("readings", select="*") if x["month"] == d0.isoformat()]
    ex = get("expenses", select="*,expense_types(name)", exp_date=[f"gte.{d0}", f"lt.{d1}"])
    dr = get("device_readings", select="*"); sa = get("sales", select="*", sale_date=[f"gte.{d0}", f"lt.{d1}"])
    ta = get("tariffs", select="*", order="valid_from.desc")
    ls = get("app_settings", select="*", key="eq.loss_pct"); LP = float(ls[0]["value"]) if ls else 8.0
    pts = {p["id"]: p["name"] for p in get("points", select="id,name")}
    tf = next((float(t["price"]) for t in ta if t["valid_from"] <= d0.isoformat()), 0)

    L = [{k: (float(v) if k not in ("firm","point_id","point","source") else v) for k, v in r.items()} for r in rp]
    T = {"point": "Жами (умумий)", "point_id": None}
    for k in ("obtained","sold","revenue","electricity","commission","vat","turnover_tax","profit_tax","expenses","profit"):
        T[k] = sum(o[k] for o in L)
    L.append(T)
    pc = lambda o: (o["obtained"] - o["sold"]) / o["obtained"] * 100 if o["obtained"] else 0.0
    title = f"{MN[d0.month-1]} {d0.year}"

    def rows(o):
        P = o["point_id"]; r_ = [x for x in rd if not P or x["point_id"] == P]
        S = lambda k: sum(float(x[k]) for x in r_)
        e = {}
        for x in ex:
            if not P or x["point_id"] == P:
                n = (x.get("expense_types") or {}).get("name", "Бошқа"); e[n] = e.get(n, 0) + float(x["amount"])
        ls_ = o["obtained"] - o["sold"]; K_, M = "кВт·с", "сўм"
        return ([["Premium Energy — электр зарядка ҳисоботи"], ["Ой", title], ["Нуқта", o["point"]], [],
            ["1. Давлатдан олинган ток"], ["Ой бошидаги кўрсаткич", S("start_kwh"), K_], ["Ой охиридаги кўрсаткич", S("end_kwh"), K_],
            ["Олинган ток", o["obtained"], K_], ["Давлат тарифи", tf, M+"/"+K_], ["Ток харажати", o["electricity"], M], [],
            ["2. Сотилган ток"], ["Сотилган ток", o["sold"], K_], ["Тушум", o["revenue"], M],
            ["Ўртача сотиш нархи", o["revenue"]/o["sold"] if o["sold"] else 0, M+"/"+K_], [],
            ["3. Йўқотиш"], ["Йўқотиш", ls_, K_], ["Йўқотиш %", ls_/o["obtained"] if o["obtained"] else 0, "%"], [],
            ["4. Чиқимлар"]] + [[n, v, M] for n, v in e.items()] + [["Жами чиқим", o["expenses"], M], [],
            ["5. Натижа"], ["Тушум", o["revenue"], M], ["Ток харажати", -o["electricity"], M], ["Дастур комиссияси", -o["commission"], M],
            ["ҚҚС", -o["vat"], M], ["Айланма / акциз солиғи", -o["turnover_tax"], M], ["Фойда солиғи", -o["profit_tax"], M],
            ["Чиқимлар", -o["expenses"], M], ["СОФ ФОЙДА", o["profit"], M]])

    wb = Workbook(); wb.remove(wb.active)
    for o in L:
        ws = wb.create_sheet(("".join(c for c in o["point"] if c not in '\\/?*[]:'))[:31])
        for i, r in enumerate(rows(o), 1):
            for j, v in enumerate(r, 1):
                c = ws.cell(row=i, column=j, value=v)
                if j == 2 and isinstance(v, (int, float)): c.number_format = "0.0%" if len(r) > 2 and r[2] == "%" else "#,##0"
        ws.column_dimensions["A"].width = 36; ws.column_dimensions["B"].width = 18; ws["A1"].font = Font(bold=True, size=13)
    def dump(name, data):
        ws = wb.create_sheet(name)
        if not data: return
        keys = [k for k in data[0].keys() if not isinstance(data[0][k], (dict, list))]
        ws.append(keys)
        for r in data: ws.append([r.get(k) for k in keys])
    dump("Нусха-кўрсаткичлар", rd); dump("Нусха-аппарат", [x for x in dr if x["month"] == d0.isoformat()])
    dump("Нусха-сотув", sa); dump("Нусха-чиқимлар", [{**x, "type": (x.get("expense_types") or {}).get("name")} for x in ex])
    os.makedirs("out", exist_ok=True); path = f"out/Premium-Energy_{d0:%Y-%m}.xlsx"; wb.save(path)

    flag = lambda o: " ⚠" if pc(o) > LP else ""
    msg = [f"⚡ Premium Energy — {title}", "",
           f"Жами: тушум {f(T['revenue'])} сўм, соф фойда {f(T['profit'])} сўм, йўқотиш {pc(T):.1f}%{flag(T)}", ""]
    for o in L[:-1]:
        msg.append(f"• {o['point']}: тушум {f(o['revenue'])}, фойда {f(o['profit'])}, йўқотиш {pc(o):.1f}%{flag(o)}")
    hi = [o["point"] for o in L[:-1] if pc(o) > LP]
    if hi: msg += ["", f"⚠ Йўқотиш чегарадан ({LP:g}%) ошган: {', '.join(hi)}"]
    text = "\n".join(msg); print(text)
    tg, chat = os.environ.get("TG_TOKEN"), os.environ.get("TG_CHAT_ID")
    if not (tg and chat): print("TG_TOKEN/TG_CHAT_ID йўқ: фақат файл сақланди:", path); return
    api = f"https://api.telegram.org/bot{tg}"
    requests.post(api + "/sendMessage", data={"chat_id": chat, "text": text}, timeout=30).raise_for_status()
    with open(path, "rb") as fh:
        requests.post(api + "/sendDocument", data={"chat_id": chat, "caption": f"Ҳисобот ва нусха — {title}"}, files={"document": fh}, timeout=60).raise_for_status()

if __name__ == "__main__": main()
