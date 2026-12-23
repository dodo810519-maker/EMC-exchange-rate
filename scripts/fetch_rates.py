"""抓四家銀行牌告，寫入 data/latest.json。給本機或 GitHub Actions 用。"""

import json
import re
import sys
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "data" / "latest.json"
TZ = timezone(timedelta(hours=8))
UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36"

BANKS = {
    "cathay": {
        "name": "國泰世華銀行",
        "basis": "數位通路優惠",
        "url": "https://www.cathaybk.com.tw/cathaybk/personal/product/deposit/currency-billboard/",
    },
    "esun": {
        "name": "玉山銀行",
        "basis": "網銀/App優惠",
        "url": "https://www.esunbank.com/zh-tw/personal/deposit/rate/forex/foreign-exchange-rates",
    },
    "sinopac": {
        "name": "永豐銀行",
        "basis": "網銀優惠",
        "url": "https://mma.sinopac.com/ws/share/rate/ws_exchange.ashx",
        "page": "https://bank.sinopac.com/mma8/bank/html/rate/bank_ExchangeRate.html",
    },
    "first": {
        "name": "第一銀行",
        "basis": "數位通路優惠",
        "url": "https://ibank.firstbank.com.tw/NetBank/7/0201.html?sh=none",
    },
}


def fetch_text(url):
    request = urllib.request.Request(
        url,
        headers={"User-Agent": UA, "Accept-Language": "zh-TW,zh;q=0.9,en;q=0.8"},
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return response.read().decode("utf-8", "replace")


def round6(value):
    return round(float(value), 6)


def quote(buy, sell):
    buy = float(buy)
    sell = float(sell)
    if buy <= 0 or sell <= 0:
        raise ValueError(f"牌告價格不合理（買入 {buy}、賣出 {sell}）")
    return {"buy": round6(buy), "sell": round6(sell), "mid": round6((buy + sell) / 2)}


def cross(eur, usd):
    return {
        "buy": round6(eur["sell"] / usd["buy"]),
        "sell": round6(eur["buy"] / usd["sell"]),
        "mid": round6(((eur["buy"] + eur["sell"]) / 2) / ((usd["buy"] + usd["sell"]) / 2)),
    }


def convert_board_time(raw):
    text = re.sub(r"\s+", " ", raw).strip()
    found = re.search(
        r"(\d{4})\s*[年/\-.]\s*(\d{1,2})\s*[月/\-.]\s*(\d{1,2})\s*日?\s+(\d{1,2}:\d{2}(?::\d{2})?)",
        text,
    )
    if not found:
        return text
    clock = found.group(4) if len(found.group(4)) > 5 else found.group(4) + ":00"
    return f"{int(found.group(1)):04d}-{int(found.group(2)):02d}-{int(found.group(3)):02d} {clock}"


def bank_result(bank_id, quoted_at, usd, eur):
    meta = BANKS[bank_id]
    return {
        "id": bank_id,
        "name": meta["name"],
        "basis": meta["basis"],
        "sourceUrl": meta.get("page", meta["url"]),
        "quotedAt": quoted_at,
        "error": None,
        "pairs": {"USD/NTD": usd, "EUR/NTD": eur, "EUR/USD": cross(eur, usd)},
    }


def parse_cathay(html):
    time = re.search(r"資料時間 Board time：</span>\s*<span>([^<]+)</span>", html)
    if not time:
        raise ValueError("找不到國泰世華牌告時間")

    def spot(label):
        found = re.search(
            rf"cubre-m-currency__name\">\s*{label}\s*</div>[\s\S]{{0,4000}}?數位通路優惠匯率[\s\S]{{0,600}}?<div>([\d.]+)</div>[\s\S]{{0,250}}?<div>([\d.]+)</div>",
            html,
        )
        if not found:
            raise ValueError(f"找不到國泰世華 {label} 數位通路優惠匯率")
        return quote(found.group(1), found.group(2))

    return bank_result("cathay", convert_board_time(time.group(1)), spot("美元USD"), spot("歐元EUR"))


def parse_esun(html):
    time = re.search(r'id="dataTime">([^<]+)<', html)
    if not time:
        raise ValueError("找不到玉山牌告時間")

    def spot(code):
        found = re.search(
            rf'class="[^"]*\b{code}\b[^"]*currency"[\s\S]{{0,4500}}?class="BuyIncreaseRate">([\d.]+)</div>[\s\S]{{0,300}}?class="SellDecreaseRate">([\d.]+)</div>',
            html,
        )
        if not found:
            raise ValueError(f"找不到玉山 {code} 網銀優惠匯率")
        return quote(found.group(1), found.group(2))

    return bank_result("esun", convert_board_time(time.group(1)), spot("USD"), spot("EUR"))


def parse_sinopac(raw):
    text = raw.strip()
    if text.startswith("genREMITResult"):
        text = re.sub(r"^genREMITResult\(", "", text)
        text = re.sub(r"\)\s*;?\s*$", "", text)
    payload = json.loads(text)
    block = payload[0] if isinstance(payload, list) else payload
    time = re.search(r"報價時間：(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2})", str(block.get("TitleInfo", "")))
    if not time:
        raise ValueError("找不到永豐報價時間")
    rows = block.get("SubInfo") or []
    usd = next(row for row in rows if row.get("DataValue4") == "USD")
    eur = next(row for row in rows if row.get("DataValue4") == "EUR")
    return bank_result(
        "sinopac",
        convert_board_time(time.group(1)),
        quote(usd["DataValue2"], float(usd["DataValue3"]) - 0.03),
        quote(eur["DataValue2"], float(eur["DataValue3"]) - 0.06),
    )


def parse_first(html):
    time = re.search(
        r"(?:Effective Date of Data|資料生效日期)[\s\S]{0,24}?(\d{4}/\d{2}/\d{2}\s+\d{2}:\d{2}:\d{2})",
        html,
    )
    if not time:
        raise ValueError("找不到第一銀行牌告時間")

    def spot(code):
        found = re.search(
            rf'alt="[^"]*{code}[^"]*"[\s\S]{{0,2500}}?(?:Spot|即期)</td>[\s\S]{{0,600}}?(\d+\.\d+)[\s\S]{{0,400}}?(\d+\.\d+)',
            html,
        )
        if not found:
            raise ValueError(f"找不到第一銀行 {code} 即期匯率")
        cut = 0.03 if code == "USD" else 0.05
        return quote(float(found.group(1)) + cut, float(found.group(2)) - cut)

    return bank_result("first", convert_board_time(time.group(1)), spot("USD"), spot("EUR"))


def fetch_bank(bank_id):
    html = fetch_text(BANKS[bank_id]["url"])
    return {"cathay": parse_cathay, "esun": parse_esun, "sinopac": parse_sinopac, "first": parse_first}[bank_id](html)


def read_previous():
    if not OUT.exists():
        return None
    return json.loads(OUT.read_text(encoding="utf-8"))


def taipei_now():
    return datetime.now(TZ)


def next_label(now, scheduled_date):
    today = now.strftime("%Y-%m-%d")
    if now.hour < 9:
        return today + " 09:00"
    if scheduled_date == today:
        return (now + timedelta(days=1)).strftime("%Y-%m-%d") + " 09:00"
    return today + " 09:00"


def day_sells(banks):
    sells = {}
    for bank in banks:
        if bank.get("error"):
            continue
        pairs = bank.get("pairs") or {}
        if not pairs:
            continue
        row = {}
        for key in ("EUR/USD", "EUR/NTD", "USD/NTD"):
            pair = pairs.get(key) or {}
            sell = pair.get("sell")
            if sell:
                row[key] = sell
        if row:
            sells[bank["id"]] = row
    return sells


def kept_history(previous):
    return [
        row for row in ((previous or {}).get("history") or [])
        if row.get("date") and row.get("banks")
    ]


def record_morning(previous, fetched_at, banks, trigger, started):
    """Keep the 09:00 scheduled capture. Later fetches must not replace it."""
    history = kept_history(previous)
    today = started.strftime("%Y-%m-%d")
    already = any(row.get("date") == today for row in history)
    if trigger == "schedule" and started.hour == 9 and not already:
        sells = day_sells(banks)
        if sells:
            history.append({"date": today, "fetchedAt": fetched_at, "banks": sells})
            history.sort(key=lambda row: row.get("date") or "")
            already = True
    scheduled = (previous or {}).get("lastScheduledDate")
    if trigger == "schedule" and (started.hour > 9 or already):
        scheduled = today
    return history, scheduled


def main():
    trigger = sys.argv[1] if len(sys.argv) > 1 else "manual"
    previous = read_previous()
    started = taipei_now()
    banks = []
    for bank_id in ("cathay", "esun", "sinopac", "first"):
        try:
            banks.append(fetch_bank(bank_id))
            print(BANKS[bank_id]["name"], "已更新")
        except Exception as err:
            kept = None
            if previous:
                kept = next((item for item in previous.get("banks") or [] if item.get("id") == bank_id), None)
            message = str(err)
            if kept and kept.get("pairs"):
                kept["error"] = "這次更新失敗，以下仍是上次成功的牌告。" + message
                banks.append(kept)
            else:
                meta = BANKS[bank_id]
                banks.append({
                    "id": bank_id,
                    "name": meta["name"],
                    "basis": meta["basis"],
                    "sourceUrl": meta.get("page", meta["url"]),
                    "quotedAt": None,
                    "error": message,
                    "pairs": None,
                })
            print(BANKS[bank_id]["name"], "失敗", message)

    now = taipei_now()
    fetched_at = now.strftime("%Y-%m-%d %H:%M:%S")
    history, scheduled = record_morning(previous, fetched_at, banks, trigger, started)
    snapshot = {
        "fetchedAt": fetched_at,
        "trigger": trigger,
        "lastScheduledDate": scheduled,
        "nextAutoUpdate": next_label(now, scheduled),
        "history": history,
        "banks": banks,
        "empty": False,
    }
    OUT.parent.mkdir(exist_ok=True)
    OUT.write_text(json.dumps(snapshot, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print("寫入", OUT)


if __name__ == "__main__":
    main()
