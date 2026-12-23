# 台幣外匯牌告：每天 09:00（台北時間）自動抓一次，其餘時間只在手動更新時抓取。
param(
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$DataDir = Join-Path $Root 'data'
$CachePath = Join-Path $DataDir 'latest.json'
$IndexPath = Join-Path $Root 'index.html'
$Port = 8765
$Prefix = "http://127.0.0.1:$Port/"

$BankMeta = @{
    cathay  = @{ name = '國泰世華銀行'; basis = '數位通路優惠'; url = 'https://www.cathaybk.com.tw/cathaybk/personal/product/deposit/currency-billboard/' }
    esun    = @{ name = '玉山銀行'; basis = '網銀/App優惠'; url = 'https://www.esunbank.com/zh-tw/personal/deposit/rate/forex/foreign-exchange-rates' }
    sinopac = @{ name = '永豐銀行'; basis = '網銀優惠'; url = 'https://bank.sinopac.com/mma8/bank/html/rate/bank_ExchangeRate.html' }
    first   = @{ name = '第一銀行'; basis = '數位通路優惠'; url = 'https://ibank.firstbank.com.tw/NetBank/7/0201.html?sh=none' }
}

function Get-TaipeiNow {
    return [TimeZoneInfo]::ConvertTimeBySystemTimeZoneId([DateTimeOffset]::UtcNow, 'Taipei Standard Time')
}

function Format-Taipei([DateTimeOffset]$when) {
    return $when.ToString('yyyy-MM-dd HH:mm:ss')
}

function Get-WebText([string]$Url) {
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = 'GET'
    $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36'
    $req.Accept = 'text/html,application/json;q=0.9,*/*;q=0.8'
    $req.Headers.Add('Accept-Language', 'zh-TW,zh;q=0.9,en;q=0.8')
    $req.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
    $req.Timeout = 30000
    $req.ReadWriteTimeout = 30000
    $resp = $req.GetResponse()
    try {
        $stream = $resp.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8, $true)
        return $reader.ReadToEnd()
    } finally {
        $resp.Close()
    }
}

function Convert-BoardTime([string]$Raw) {
    if ([string]::IsNullOrWhiteSpace($Raw)) { return $null }
    $text = ($Raw -replace '\s+', ' ').Trim()
    $m = [regex]::Match($text, '(\d{4})\s*[年/\-\.]\s*(\d{1,2})\s*[月/\-\.]\s*(\d{1,2})\s*日?\s+(\d{1,2}:\d{2}(?::\d{2})?)')
    if (-not $m.Success) { return $text }
    $sec = $m.Groups[4].Value
    if ($sec.Length -eq 5) { $sec = "$sec:00" }
    return ('{0}-{1:D2}-{2:D2} {3}' -f [int]$m.Groups[1].Value, [int]$m.Groups[2].Value, [int]$m.Groups[3].Value, $sec)
}

function New-Quote([double]$Buy, [double]$Sell) {
    if ($Buy -le 0 -or $Sell -le 0) {
        throw "牌告價格不合理（買入 $Buy、賣出 $Sell）"
    }
    return @{
        buy  = [math]::Round($Buy, 6)
        sell = [math]::Round($Sell, 6)
        mid  = [math]::Round(($Buy + $Sell) / 2, 6)
    }
}

function New-Cross([hashtable]$Eur, [hashtable]$Usd) {
    return @{
        buy    = [math]::Round($Eur.sell / $Usd.buy, 6)
        sell   = [math]::Round($Eur.buy / $Usd.sell, 6)
        mid    = [math]::Round((($Eur.buy + $Eur.sell) / 2) / (($Usd.buy + $Usd.sell) / 2), 6)
        basis  = '由同一張優惠牌告交叉計算：賣出 = 歐元買入 / 美元賣出，買入 = 歐元賣出 / 美元買入'
    }
}

function New-BankResult([string]$Id, [string]$QuotedAt, [hashtable]$Usd, [hashtable]$Eur) {
    $meta = $BankMeta[$Id]
    return @{
        id        = $Id
        name      = $meta.name
        basis     = $meta.basis
        sourceUrl = $meta.url
        quotedAt  = $QuotedAt
        error     = $null
        pairs     = @{
            'USD/NTD' = $Usd
            'EUR/NTD' = $Eur
            'EUR/USD' = (New-Cross $Eur $Usd)
        }
    }
}

function Get-Cathay {
    $html = Get-WebText $BankMeta.cathay.url
    $timeMatch = [regex]::Match($html, '資料時間 Board time：</span>\s*<span>([^<]+)</span>')
    if (-not $timeMatch.Success) { throw '找不到國泰世華牌告時間' }
    $quotedAt = Convert-BoardTime $timeMatch.Groups[1].Value

    function Read-Spot([string]$Label) {
        $pattern = 'cubre-m-currency__name">\s*' + [regex]::Escape($Label) + '\s*</div>[\s\S]{0,4000}?數位通路優惠匯率[\s\S]{0,600}?<div>([\d.]+)</div>[\s\S]{0,250}?<div>([\d.]+)</div>'
        $m = [regex]::Match($html, $pattern)
        if (-not $m.Success) { throw "找不到國泰世華 $Label 數位通路優惠匯率" }
        return New-Quote ([double]$m.Groups[1].Value) ([double]$m.Groups[2].Value)
    }

    return New-BankResult 'cathay' $quotedAt (Read-Spot '美元USD') (Read-Spot '歐元EUR')
}

function Get-Esun {
    $html = Get-WebText $BankMeta.esun.url
    $timeMatch = [regex]::Match($html, 'id="dataTime">([^<]+)<')
    if (-not $timeMatch.Success) { throw '找不到玉山牌告時間' }
    $quotedAt = Convert-BoardTime $timeMatch.Groups[1].Value

    function Read-Spot([string]$Code) {
        $pattern = 'class="[^"]*\b' + $Code + '\b[^"]*currency"[\s\S]{0,4500}?class="BuyIncreaseRate">([\d.]+)</div>[\s\S]{0,300}?class="SellDecreaseRate">([\d.]+)</div>'
        $m = [regex]::Match($html, $pattern)
        if (-not $m.Success) { throw "找不到玉山 $Code 網銀優惠匯率" }
        return New-Quote ([double]$m.Groups[1].Value) ([double]$m.Groups[2].Value)
    }

    return New-BankResult 'esun' $quotedAt (Read-Spot 'USD') (Read-Spot 'EUR')
}

function Get-Sinopac {
    $raw = Get-WebText 'https://mma.sinopac.com/ws/share/rate/ws_exchange.ashx'
    $trimmed = $raw.Trim()
    if ($trimmed.StartsWith('genREMITResult')) {
        $trimmed = [regex]::Match($trimmed, 'genREMITResult\((.*)\)\s*;?\s*$', 'Singleline').Groups[1].Value
    }
    $payload = $trimmed | ConvertFrom-Json
    $block = $payload
    if ($payload -is [System.Array]) { $block = $payload[0] }
    $title = [string]$block.TitleInfo
    $timeMatch = [regex]::Match($title, '報價時間：(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2})')
    if (-not $timeMatch.Success) { throw '找不到永豐報價時間' }
    $quotedAt = Convert-BoardTime $timeMatch.Groups[1].Value

    $usdRow = $block.SubInfo | Where-Object { $_.DataValue4 -eq 'USD' } | Select-Object -First 1
    $eurRow = $block.SubInfo | Where-Object { $_.DataValue4 -eq 'EUR' } | Select-Object -First 1
    if (-not $usdRow -or -not $eurRow) { throw '永豐牌告缺少美元或歐元' }

    return New-BankResult 'sinopac' $quotedAt (New-Quote ([double]$usdRow.DataValue2) ([double]$usdRow.DataValue3 - 0.03)) (New-Quote ([double]$eurRow.DataValue2) ([double]$eurRow.DataValue3 - 0.06))
}

function Get-First {
    $html = Get-WebText $BankMeta.first.url
    $timeMatch = [regex]::Match($html, '(?:Effective Date of Data|資料生效日期)[\s\S]{0,24}?(\d{4}/\d{2}/\d{2}\s+\d{2}:\d{2}:\d{2})')
    if (-not $timeMatch.Success) { throw '找不到第一銀行牌告時間' }
    $quotedAt = Convert-BoardTime $timeMatch.Groups[1].Value

    function Read-Spot([string]$Code) {
        $pattern = 'alt="[^"]*' + $Code + '[^"]*"[\s\S]{0,2500}?(?:Spot|即期)</td>[\s\S]{0,600}?(\d+\.\d+)[\s\S]{0,400}?(\d+\.\d+)'
        $m = [regex]::Match($html, $pattern)
        if (-not $m.Success) { throw "找不到第一銀行 $Code 即期匯率" }
        $cut = $(if ($Code -eq 'USD') { 0.03 } else { 0.05 })
        return New-Quote ([double]$m.Groups[1].Value + $cut) ([double]$m.Groups[2].Value - $cut)
    }

    return New-BankResult 'first' $quotedAt (Read-Spot 'USD') (Read-Spot 'EUR')
}

function Get-BankById([string]$Id) {
    switch ($Id) {
        'cathay' { return Get-Cathay }
        'esun' { return Get-Esun }
        'sinopac' { return Get-Sinopac }
        'first' { return Get-First }
        default { throw "未知銀行 $Id" }
    }
}

function Get-PairSell($Pairs, [string]$Key) {
    if (-not $Pairs) { return $null }
    $pair = $Pairs.$Key
    if (-not $pair -or $null -eq $pair.sell) { return $null }
    $sell = [double]$pair.sell
    if ($sell -le 0) { return $null }
    return $sell
}

function Get-HistoryDays($Previous) {
    $kept = @()
    if ($Previous -and $Previous.history) {
        foreach ($day in @($Previous.history)) {
            if ([string]$day.date -and $day.banks) {
                $kept += @{
                    date      = [string]$day.date
                    fetchedAt = [string]$day.fetchedAt
                    banks     = $day.banks
                }
            }
        }
    }
    return @($kept)
}

function Get-MorningSells($Banks) {
    $sells = @{}
    foreach ($bank in @($Banks)) {
        if ($bank.error -or -not $bank.pairs) { continue }
        $row = @{
            'EUR/USD' = (Get-PairSell $bank.pairs 'EUR/USD')
            'EUR/NTD' = (Get-PairSell $bank.pairs 'EUR/NTD')
            'USD/NTD' = (Get-PairSell $bank.pairs 'USD/NTD')
        }
        if ($null -ne $row['EUR/USD'] -or $null -ne $row['EUR/NTD'] -or $null -ne $row['USD/NTD']) {
            $sells[[string]$bank.id] = $row
        }
    }
    return $sells
}

function Read-Cache {
    if (-not (Test-Path $CachePath)) { return $null }
    $text = [System.IO.File]::ReadAllText($CachePath, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return ($text | ConvertFrom-Json)
}

function Write-Cache($Data) {
    if (-not (Test-Path $DataDir)) {
        New-Item -ItemType Directory -Path $DataDir | Out-Null
    }
    $json = $Data | ConvertTo-Json -Depth 8
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($CachePath, $json, $utf8)
}

function Test-DueForScheduled([object]$Data, [DateTimeOffset]$Now) {
    $nine = Get-Date -Date $Now.Date -Hour 9 -Minute 0 -Second 0
    $nineOffset = [DateTimeOffset]::new($nine, $Now.Offset)
    if ($Now -lt $nineOffset) { return $false }
    $today = $Now.ToString('yyyy-MM-dd')
    if ($null -eq $Data) { return $true }
    return ([string]$Data.lastScheduledDate -ne $today)
}

function Update-Snapshot([string]$Trigger) {
    $previous = $script:Snapshot
    $started = Get-TaipeiNow
    $banks = @()
    foreach ($id in @('cathay', 'esun', 'sinopac', 'first')) {
        try {
            $banks += Get-BankById $id
            Write-Host ("  {0} 已更新" -f $BankMeta[$id].name)
        } catch {
            Write-Host ("  {0} 失敗：{1}" -f $BankMeta[$id].name, $_.Exception.Message)
            $kept = $null
            if ($previous -and $previous.banks) {
                $kept = @($previous.banks) | Where-Object { $_.id -eq $id } | Select-Object -First 1
            }
            if ($kept) {
                $kept['error'] = "這次更新失敗，以下仍是上次成功的牌告。$($_.Exception.Message)"
                $banks += $kept
            } else {
                $banks += @{
                    id        = $id
                    name      = $BankMeta[$id].name
                    basis     = $BankMeta[$id].basis
                    sourceUrl = $BankMeta[$id].url
                    quotedAt  = $null
                    error     = $_.Exception.Message
                    pairs     = $null
                }
            }
        }
    }

    $now = Get-TaipeiNow
    $freshCount = @($banks | Where-Object { -not $_.error }).Count
    $okCount = @($banks | Where-Object { -not $_.error -or ($_.pairs -and $_.error -like '這次更新失敗*') }).Count
    $history = @(Get-HistoryDays $previous)
    $today = $started.ToString('yyyy-MM-dd')
    $already = $false
    foreach ($day in $history) {
        if ([string]$day.date -eq $today) { $already = $true }
    }
    $fetchedAt = Format-Taipei $now
    if ($Trigger -eq 'schedule' -and $started.Hour -eq 9 -and -not $already) {
        $sells = Get-MorningSells $banks
        if ($sells.Count -gt 0) {
            $history += @{
                date      = $today
                fetchedAt = $fetchedAt
                banks     = $sells
            }
            $already = $true
        }
    }
    $scheduledDate = $null
    if ($previous -and $previous.lastScheduledDate) {
        $scheduledDate = [string]$previous.lastScheduledDate
    }
    if ($Trigger -eq 'schedule' -and ($started.Hour -gt 9 -or $already)) {
        $scheduledDate = $today
    }

    $script:Snapshot = @{
        fetchedAt         = $fetchedAt
        fetchedAtIso      = $now.ToString('o')
        trigger           = $Trigger
        lastScheduledDate = $scheduledDate
        nextAutoUpdate    = (Get-NextAutoLabel $now $scheduledDate)
        history           = @($history)
        bankCount         = 4
        freshCount        = $freshCount
        keptCount         = $okCount
        banks             = $banks
    }
    Write-Cache $script:Snapshot
    return $script:Snapshot
}

function Get-NextAutoLabel([DateTimeOffset]$Now, [string]$ScheduledDate) {
    $today = $Now.ToString('yyyy-MM-dd')
    $nine = Get-Date -Date $Now.Date -Hour 9 -Minute 0 -Second 0
    $nineOffset = [DateTimeOffset]::new($nine, $Now.Offset)
    if ($Now -lt $nineOffset) {
        return ($today + ' 09:00')
    }
    if ($ScheduledDate -eq $today) {
        return ($Now.AddDays(1).ToString('yyyy-MM-dd') + ' 09:00')
    }
    return ($today + ' 09:00')
}

function Get-PublicSnapshot {
    if (-not $script:Snapshot) {
        return @{
            fetchedAt         = $null
            trigger           = $null
            lastScheduledDate = $null
            nextAutoUpdate    = (Get-NextAutoLabel (Get-TaipeiNow) $null)
            history           = @()
            banks             = @()
            empty             = $true
        }
    }
    $now = Get-TaipeiNow
    $copy = $script:Snapshot
    $copy.nextAutoUpdate = Get-NextAutoLabel $now ([string]$copy.lastScheduledDate)
    $copy.empty = $false
    return $copy
}

function Send-Bytes($Context, [int]$Status, [string]$ContentType, [byte[]]$Bytes) {
    $res = $Context.Response
    $res.StatusCode = $Status
    $res.ContentType = $ContentType
    $res.Headers.Add('Cache-Control', 'no-store')
    $res.ContentLength64 = $Bytes.Length
    $res.OutputStream.Write($Bytes, 0, $Bytes.Length)
    $res.Close()
}

function Send-Json($Context, [int]$Status, $Obj) {
    $json = $Obj | ConvertTo-Json -Depth 8 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    Send-Bytes $Context $Status 'application/json; charset=utf-8' $bytes
}

function Send-Text($Context, [int]$Status, [string]$ContentType, [string]$Text) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    Send-Bytes $Context $Status $ContentType $bytes
}

function Handle-Request($Context) {
    $path = $Context.Request.Url.AbsolutePath
    $method = $Context.Request.HttpMethod
    try {
        if ($path -eq '/' -and $method -eq 'GET') {
            $html = [System.IO.File]::ReadAllText($IndexPath, [System.Text.Encoding]::UTF8)
            Send-Text $Context 200 'text/html; charset=utf-8' $html
            return
        }
        if ($path -eq '/api/rates' -and $method -eq 'GET') {
            Send-Json $Context 200 (Get-PublicSnapshot)
            return
        }
        if ($path -eq '/api/refresh' -and ($method -eq 'POST' -or $method -eq 'GET')) {
            Write-Host '手動更新...'
            $data = Update-Snapshot 'manual'
            Send-Json $Context 200 $data
            return
        }
        Send-Text $Context 404 'text/plain; charset=utf-8' '找不到頁面'
    } catch {
        Write-Host ("要求失敗：{0}" -f $_.Exception.Message)
        try {
            Send-Json $Context 500 @{ error = $_.Exception.Message }
        } catch { }
    }
}

function Import-SnapshotFromDisk {
    $loaded = Read-Cache
    if (-not $loaded) { return }
    $banks = @()
    foreach ($bank in @($loaded.banks)) {
        $banks += @{
            id        = [string]$bank.id
            name      = [string]$bank.name
            basis     = [string]$bank.basis
            sourceUrl = [string]$bank.sourceUrl
            quotedAt  = $(if ($bank.quotedAt) { [string]$bank.quotedAt } else { $null })
            error     = $(if ($bank.error) { [string]$bank.error } else { $null })
            pairs     = $(if ($bank.pairs) { $bank.pairs } else { $null })
        }
    }
    $script:Snapshot = @{
        fetchedAt         = [string]$loaded.fetchedAt
        fetchedAtIso      = [string]$loaded.fetchedAtIso
        trigger           = [string]$loaded.trigger
        lastScheduledDate = $(if ($loaded.lastScheduledDate) { [string]$loaded.lastScheduledDate } else { $null })
        nextAutoUpdate    = [string]$loaded.nextAutoUpdate
        history           = $(if ($loaded.history) { @($loaded.history) } else { @() })
        banks             = $banks
    }
}

if ($SelfTest) {
    $result = Update-Snapshot 'manual'
    $result | ConvertTo-Json -Depth 8
    exit 0
}

Import-SnapshotFromDisk
$now = Get-TaipeiNow
$morningDue = Test-DueForScheduled $(if ($script:Snapshot) { $script:Snapshot } else { $null }) $now
if ((-not $script:Snapshot) -and -not $morningDue) {
    Write-Host ("台北時間 {0}，開始抓取四家銀行牌告..." -f (Format-Taipei $now))
    Update-Snapshot 'startup' | Out-Null
} elseif ((-not $script:Snapshot) -or $morningDue) {
    Write-Host ("台北時間 {0}，開始抓取四家銀行牌告..." -f (Format-Taipei $now))
    Update-Snapshot 'schedule' | Out-Null
} else {
    Write-Host ("使用已儲存的牌告（抓取於 {0}）。今天 09:00 的自動更新已完成。" -f $script:Snapshot.fetchedAt)
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($Prefix)
$listener.Start()
Write-Host "匯率頁面已啟動：$Prefix"
Write-Host '關掉這個視窗就會停止更新。'
Start-Process $Prefix

$pending = $listener.BeginGetContext($null, $null)
while ($listener.IsListening) {
    $signaled = $pending.AsyncWaitHandle.WaitOne(20000)
    if ($signaled) {
        try {
            $ctx = $listener.EndGetContext($pending)
        } catch {
            break
        }
        $pending = $listener.BeginGetContext($null, $null)
        Handle-Request $ctx
    }

    $tick = Get-TaipeiNow
    if (Test-DueForScheduled $script:Snapshot $tick) {
        Write-Host ("台北時間 {0}，執行 09:00 自動更新..." -f (Format-Taipei $tick))
        try {
            Update-Snapshot 'schedule' | Out-Null
        } catch {
            Write-Host ("自動更新失敗：{0}" -f $_.Exception.Message)
        }
    }
}
