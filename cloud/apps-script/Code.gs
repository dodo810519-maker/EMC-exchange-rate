var STORE_KEY = "fx-snapshot";
var UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36";

var BANKS = {
  cathay: {
    name: "國泰世華銀行",
    basis: "即期",
    url: "https://www.cathaybk.com.tw/cathaybk/personal/product/deposit/currency-billboard/"
  },
  esun: {
    name: "玉山銀行",
    basis: "即期",
    url: "https://www.esunbank.com/zh-tw/personal/deposit/rate/forex/foreign-exchange-rates"
  },
  sinopac: {
    name: "永豐銀行",
    basis: "匯款（即期）",
    url: "https://mma.sinopac.com/ws/share/rate/ws_exchange.ashx"
  },
  first: {
    name: "第一銀行",
    basis: "即期",
    url: "https://ibank.firstbank.com.tw/NetBank/7/0201.html?sh=none"
  }
};

function doGet() {
  return HtmlService.createHtmlOutputFromFile("Index")
    .setTitle("EMC exchange rate")
    .setXFrameOptionsMode(HtmlService.XFrameOptionsMode.ALLOWALL);
}

function getRates() {
  var now = taipeiNow();
  var saved = readSnapshot();
  if (isDue(saved, now)) return updateSnapshot("startup");
  return withNext(saved || emptySnapshot(now), now);
}

function refreshRates() {
  return updateSnapshot("manual");
}

function runMorningUpdate() {
  updateSnapshot("schedule");
}

function installDailyTrigger() {
  var triggers = ScriptApp.getProjectTriggers();
  triggers.forEach(function (trigger) {
    if (trigger.getHandlerFunction() === "runMorningUpdate") ScriptApp.deleteTrigger(trigger);
  });
  ScriptApp.newTrigger("runMorningUpdate")
    .timeBased()
    .atHour(9)
    .everyDays(1)
    .inTimezone("Asia/Taipei")
    .create();
}

function updateSnapshot(trigger) {
  var lock = LockService.getScriptLock();
  lock.waitLock(30000);
  try {
    var previous = readSnapshot();
    var banks = ["cathay", "esun", "sinopac", "first"].map(function (id) {
      try {
        return fetchBank(id);
      } catch (err) {
        var kept = findBank(previous, id);
        var message = String(err && err.message ? err.message : err);
        if (kept && kept.pairs) {
          kept.error = "這次更新失敗，以下仍是上次成功的牌告。" + message;
          return kept;
        }
        return {
          id: id,
          name: BANKS[id].name,
          basis: BANKS[id].basis,
          sourceUrl: sourcePage(id),
          quotedAt: null,
          error: message,
          pairs: null
        };
      }
    });

    var now = taipeiNow();
    var freshCount = banks.filter(function (bank) { return !bank.error; }).length;
    var scheduledDate = previous && previous.lastScheduledDate ? previous.lastScheduledDate : null;
    if (freshCount > 0 && now.hour >= 9) scheduledDate = now.date;

    var snapshot = {
      fetchedAt: now.stamp,
      trigger: trigger,
      lastScheduledDate: scheduledDate,
      nextAutoUpdate: nextLabel(now, scheduledDate),
      history: appendHistory(previous, now.stamp, banks),
      banks: banks,
      empty: false
    };
    PropertiesService.getScriptProperties().setProperty(STORE_KEY, JSON.stringify(snapshot));
    return snapshot;
  } finally {
    lock.releaseLock();
  }
}

function fetchBank(id) {
  var html = fetchText(BANKS[id].url);
  if (id === "cathay") return parseCathay(html);
  if (id === "esun") return parseEsun(html);
  if (id === "sinopac") return parseSinopac(html);
  if (id === "first") return parseFirst(html);
  throw new Error("未知銀行");
}

function parseCathay(html) {
  var time = html.match(/資料時間 Board time：<\/span>\s*<span>([^<]+)<\/span>/);
  if (!time) throw new Error("找不到國泰世華牌告時間");
  return bankResult("cathay", convertBoardTime(time[1]), spotByLabel(html, "美元USD"), spotByLabel(html, "歐元EUR"));
}

function spotByLabel(html, label) {
  var re = new RegExp("cubre-m-currency__name\">\\s*" + label + "\\s*</div>[\\s\\S]{0,2500}?即期匯率[\\s\\S]{0,600}?<div>([\\d.]+)</div>[\\s\\S]{0,250}?<div>([\\d.]+)</div>");
  var found = html.match(re);
  if (!found) throw new Error("找不到國泰世華 " + label + " 即期匯率");
  return quote(found[1], found[2]);
}

function parseEsun(html) {
  var time = html.match(/id="dataTime">([^<]+)</);
  if (!time) throw new Error("找不到玉山牌告時間");
  return bankResult("esun", convertBoardTime(time[1]), spotByCode(html, "USD"), spotByCode(html, "EUR"));
}

function spotByCode(html, code) {
  var re = new RegExp('class="[^"]*\\b' + code + '\\b[^"]*currency"[\\s\\S]{0,3500}?class="BBoardRate">([\\d.]+)</div>[\\s\\S]{0,300}?class="SBoardRate">([\\d.]+)</div>');
  var found = html.match(re);
  if (!found) throw new Error("找不到玉山 " + code + " 即期匯率");
  return quote(found[1], found[2]);
}

function parseSinopac(raw) {
  var text = String(raw).trim();
  if (text.indexOf("genREMITResult") === 0) {
    text = text.replace(/^genREMITResult\(/, "").replace(/\)\s*;?\s*$/, "");
  }
  var payload = JSON.parse(text);
  var block = Array.isArray(payload) ? payload[0] : payload;
  var time = String(block.TitleInfo || "").match(/報價時間：(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2})/);
  if (!time) throw new Error("找不到永豐報價時間");
  var usd = (block.SubInfo || []).filter(function (row) { return row.DataValue4 === "USD"; })[0];
  var eur = (block.SubInfo || []).filter(function (row) { return row.DataValue4 === "EUR"; })[0];
  if (!usd || !eur) throw new Error("永豐牌告缺少美元或歐元");
  return bankResult("sinopac", convertBoardTime(time[1]), quote(usd.DataValue2, usd.DataValue3), quote(eur.DataValue2, eur.DataValue3));
}

function parseFirst(html) {
  var time = html.match(/(?:Effective Date of Data|資料生效日期)[\s\S]{0,24}?(\d{4}\/\d{2}\/\d{2}\s+\d{2}:\d{2}:\d{2})/);
  if (!time) throw new Error("找不到第一銀行牌告時間");
  return bankResult("first", convertBoardTime(time[1]), spotFirst(html, "USD"), spotFirst(html, "EUR"));
}

function spotFirst(html, code) {
  var re = new RegExp('alt="[^"]*' + code + '[^"]*"[\\s\\S]{0,2500}?(?:Spot|即期)</td>[\\s\\S]{0,600}?(\\d+\\.\\d+)[\\s\\S]{0,400}?(\\d+\\.\\d+)');
  var found = html.match(re);
  if (!found) throw new Error("找不到第一銀行 " + code + " 即期匯率");
  return quote(found[1], found[2]);
}

function bankResult(id, quotedAt, usd, eur) {
  return {
    id: id,
    name: BANKS[id].name,
    basis: BANKS[id].basis,
    sourceUrl: sourcePage(id),
    quotedAt: quotedAt,
    error: null,
    pairs: {
      "USD/NTD": usd,
      "EUR/NTD": eur,
      "EUR/USD": {
        buy: round6(eur.buy / usd.sell),
        sell: round6(eur.sell / usd.buy),
        mid: round6(((eur.buy + eur.sell) / 2) / ((usd.buy + usd.sell) / 2))
      }
    }
  };
}

function sourcePage(id) {
  if (id === "sinopac") return "https://bank.sinopac.com/mma8/bank/html/rate/bank_ExchangeRate.html";
  return BANKS[id].url;
}

function quote(buy, sell) {
  var b = Number(buy);
  var s = Number(sell);
  if (!(b > 0) || !(s > 0)) throw new Error("牌告價格不合理（買入 " + buy + "、賣出 " + sell + "）");
  return { buy: round6(b), sell: round6(s), mid: round6((b + s) / 2) };
}

function round6(n) {
  return Math.round(n * 1000000) / 1000000;
}

function convertBoardTime(raw) {
  var text = String(raw).replace(/\s+/g, " ").trim();
  var found = text.match(/(\d{4})\s*[年/\-.]\s*(\d{1,2})\s*[月/\-.]\s*(\d{1,2})\s*日?\s+(\d{1,2}:\d{2}(?::\d{2})?)/);
  if (!found) return text;
  var clock = found[4].length === 5 ? found[4] + ":00" : found[4];
  return found[1] + "-" + pad(found[2]) + "-" + pad(found[3]) + " " + clock;
}

function pad(value) {
  return ("0" + Number(value)).slice(-2);
}

function fetchText(url) {
  var response = UrlFetchApp.fetch(url, {
    muteHttpExceptions: true,
    followRedirects: true,
    headers: {
      "User-Agent": UA,
      "Accept-Language": "zh-TW,zh;q=0.9,en;q=0.8"
    }
  });
  var code = response.getResponseCode();
  if (code < 200 || code >= 300) throw new Error("讀取失敗 " + code);
  return response.getContentText("UTF-8");
}

function taipeiNow() {
  var stamp = Utilities.formatDate(new Date(), "Asia/Taipei", "yyyy-MM-dd HH:mm:ss");
  return { date: stamp.slice(0, 10), stamp: stamp, hour: Number(stamp.slice(11, 13)) };
}

function isDue(data, now) {
  if (now.hour < 9) return false;
  if (!data || !data.lastScheduledDate) return true;
  return data.lastScheduledDate !== now.date;
}

function nextLabel(now, scheduledDate) {
  if (now.hour < 9) return now.date + " 09:00";
  if (scheduledDate === now.date) return addDays(now.date, 1) + " 09:00";
  return now.date + " 09:00";
}

function addDays(isoDate, days) {
  var parts = isoDate.split("-");
  var utc = new Date(Date.UTC(Number(parts[0]), Number(parts[1]) - 1, Number(parts[2]) + days));
  return Utilities.formatDate(utc, "UTC", "yyyy-MM-dd");
}

function readSnapshot() {
  var raw = PropertiesService.getScriptProperties().getProperty(STORE_KEY);
  if (!raw) return null;
  return JSON.parse(raw);
}

function emptySnapshot(now) {
  return {
    fetchedAt: null,
    trigger: null,
    lastScheduledDate: null,
    nextAutoUpdate: nextLabel(now, null),
    history: [],
    banks: [],
    empty: true
  };
}

function appendHistory(previous, fetchedAt, banks) {
  var date = String(fetchedAt).slice(0, 10);
  var sells = {};
  banks.forEach(function (bank) {
    if (!bank.pairs) return;
    var row = {};
    ["EUR/USD", "EUR/NTD", "USD/NTD"].forEach(function (key) {
      var pair = bank.pairs[key];
      if (pair && Number(pair.sell) > 0) row[key] = pair.sell;
    });
    if (Object.keys(row).length) sells[bank.id] = row;
  });
  var history = ((previous && previous.history) || []).filter(function (row) {
    return row && row.date && row.date !== date;
  });
  if (Object.keys(sells).length) history.push({ date: date, fetchedAt: fetchedAt, banks: sells });
  history.sort(function (a, b) { return String(a.date).localeCompare(String(b.date)); });
  return history;
}

function withNext(data, now) {
  data.nextAutoUpdate = nextLabel(now, data.lastScheduledDate || null);
  return data;
}

function findBank(snapshot, id) {
  if (!snapshot || !snapshot.banks) return null;
  for (var i = 0; i < snapshot.banks.length; i++) {
    if (snapshot.banks[i].id === id) return snapshot.banks[i];
  }
  return null;
}
