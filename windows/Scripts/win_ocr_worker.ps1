# Persistent Windows 10/11 WinRT OCR Worker (Windows.Media.Ocr.OcrEngine, zh-Hant)
# Reads one base64-encoded PNG line per request from STDIN and writes compact JSON lines to STDOUT.
$ErrorActionPreference = 'SilentlyContinue'
[Console]::InputEncoding  = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

Add-Type -AssemblyName System.Runtime.WindowsRuntime | Out-Null

$asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
})[0]

function Await-WinRT($WinRtTask, $ResultType) {
    $netTask = $asTaskGeneric.MakeGenericMethod($ResultType).Invoke($null, @($WinRtTask))
    $netTask.Wait(-1) | Out-Null
    return $netTask.Result
}

[Windows.Globalization.Language, Windows.Globalization, ContentType = WindowsRuntime] | Out-Null
[Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime] | Out-Null
[Windows.Graphics.Imaging.BitmapDecoder, Windows.Foundation, ContentType = WindowsRuntime] | Out-Null
[Windows.Graphics.Imaging.SoftwareBitmap, Windows.Foundation, ContentType = WindowsRuntime] | Out-Null
[Windows.Storage.Streams.InMemoryRandomAccessStream, Windows.Storage.Streams, ContentType = WindowsRuntime] | Out-Null
[Windows.Storage.Streams.DataWriter, Windows.Storage.Streams, ContentType = WindowsRuntime] | Out-Null

$engine = $null
foreach ($tag in @('zh-Hant-TW', 'zh-Hant', 'zh-TW', 'zh-Hans-CN')) {
    try {
        $lang = [Windows.Globalization.Language]::new($tag)
        if ([Windows.Media.Ocr.OcrEngine]::IsLanguageSupported($lang)) {
            $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage($lang)
            if ($null -ne $engine) { break }
        }
    } catch {}
}
if ($null -eq $engine) {
    $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
}

while ($true) {
    $b64 = [Console]::In.ReadLine()
    if ($null -eq $b64) { break }
    if ([string]::IsNullOrWhiteSpace($b64) -or $null -eq $engine) {
        [Console]::Out.WriteLine('{"ok":false,"lines":[]}')
        [Console]::Out.Flush()
        continue
    }

    try {
        $bytes = [Convert]::FromBase64String($b64)
        $stream = [Windows.Storage.Streams.InMemoryRandomAccessStream]::new()
        $writer = [Windows.Storage.Streams.DataWriter]::new($stream.GetOutputStreamAt(0))
        $writer.WriteBytes($bytes)
        $storeTask = $writer.StoreAsync()
        $storeTask.AsTask().Wait() | Out-Null
        $writer.DetachStream() | Out-Null
        $stream.Seek(0)

        $decoder = Await-WinRT ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
        $bitmap  = Await-WinRT ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
        $ocrRes  = Await-WinRT ($engine.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult])

        $pw = [double][Math]::Max(1, $bitmap.PixelWidth)
        $ph = [double][Math]::Max(1, $bitmap.PixelHeight)

        $outLines = @()
        foreach ($line in $ocrRes.Lines) {
            if ($line.Words.Count -eq 0) { continue }
            $minX = 1e9; $minY = 1e9; $maxX = 0.0; $maxY = 0.0
            foreach ($w in $line.Words) {
                $r = $w.BoundingRect
                if ($r.X -lt $minX) { $minX = $r.X }
                if ($r.Y -lt $minY) { $minY = $r.Y }
                if (($r.X + $r.Width) -gt $maxX) { $maxX = $r.X + $r.Width }
                if (($r.Y + $r.Height) -gt $maxY) { $maxY = $r.Y + $r.Height }
            }
            $outLines += @{
                text = $line.Text
                x    = [Math]::Round($minX / $pw, 4)
                y    = [Math]::Round($minY / $ph, 4)
                w    = [Math]::Round(($maxX - $minX) / $pw, 4)
                h    = [Math]::Round(($maxY - $minY) / $ph, 4)
            }
        }

        $json = @{ ok = $true; lines = $outLines } | ConvertTo-Json -Compress -Depth 4
        [Console]::Out.WriteLine($json)
        [Console]::Out.Flush()
        $bitmap.Dispose()
        $stream.Dispose()
    } catch {
        [Console]::Out.WriteLine('{"ok":false,"lines":[]}')
        [Console]::Out.Flush()
    }
}
