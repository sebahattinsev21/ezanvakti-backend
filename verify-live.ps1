param(
    [string]$BursaDistrict = "Osmangazi",
    [int]$Port = 8080,
    [switch]$UseCredentialDialog
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
$stage = "Başlatılıyor"
$backendDirectory = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$credential = $null
$securePassword = $null
$plainPassword = $null
$proxy = $null
$httpHandler = $null
$httpClient = $null
$keepProxyRunning = $false
$originalEnvironment = @{}
$environmentNames = @("DIYANET_BASE_URL", "DIYANET_USERNAME", "DIYANET_PASSWORD", "DIYANET_COUNTRY_ID", "DIYANET_DIAGNOSTICS", "HOST", "PORT", "NODE_ENV")
foreach ($name in $environmentNames) {
    $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, "Process")
}

function Get-ResponseData($Response) {
    if ($null -ne $Response -and $null -ne $Response.PSObject.Properties["data"]) {
        return $Response.data
    }
    return $Response
}

function Get-Field($Object, [string[]]$Names) {
    if ($null -eq $Object) { return $null }
    foreach ($name in $Names) {
        $property = $Object.PSObject.Properties[$name]
        if ($null -ne $property -and $null -ne $property.Value) { return $property.Value }
    }
    return $null
}

function Get-SafeObjectSchema($Object) {
    if ($null -eq $Object) { return "<null>" }
    if ($Object -is [System.Array]) {
        if ($Object.Count -eq 0) { return "Array[0]" }
        $Object = $Object[0]
    }
    $parts = @()
    foreach ($property in $Object.PSObject.Properties) {
        if ($property.MemberType -notin @("NoteProperty", "Property", "AliasProperty")) { continue }
        $value = $property.Value
        if ($null -eq $value) { $typeName = "null" }
        elseif ($value -is [System.Array]) { $typeName = "Array[$($value.Count)]" }
        else { $typeName = $value.GetType().Name }
        $parts += ("{0}:{1}" -f $property.Name, $typeName)
    }
    if ($parts.Count -eq 0) { return $Object.GetType().Name }
    return ($parts -join ", ")
}

function Write-SafeArraySchema([string]$Label, $Json) {
    $payload = Get-ResponseData $Json
    $items = @($payload)
    $first = if ($items.Count -gt 0) { $items[0] } else { $null }
    $payloadType = if ($null -eq $payload) { "null" } else { $payload.GetType().Name }
    Write-Host ("{0}: payloadType={1}; itemCount={2}; itemSchema={3}" -f $Label, $payloadType, $items.Count, (Get-SafeObjectSchema $first)) -ForegroundColor Yellow
}

function Find-AvailablePort([int]$StartingPort) {
    $candidate = $StartingPort
    while ($candidate -le 65535) {
        $probe = New-Object -TypeName System.Net.Sockets.TcpListener -ArgumentList @([System.Net.IPAddress]::Any, $candidate)
        try {
            $probe.Start()
            $probe.Stop()
            return $candidate
        } catch {
            $probe.Stop()
            $candidate++
        }
    }
    throw "8080 ve üzerindeki uygun TCP portları bulunamadı."
}

function Start-Proxy {
    return (Start-Process -FilePath "node" -ArgumentList @("src/server.js") -WorkingDirectory $backendDirectory -PassThru -WindowStyle Hidden)
}

function Wait-Proxy([int]$ProcessId) {
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
        try {
            $health = Invoke-RestMethod "http://127.0.0.1:$Port/health" -TimeoutSec 2
            if ($health.status -eq "ok") { return }
        } catch {
            Start-Sleep -Milliseconds 300
        }
        $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        if (-not $process) { throw "Proxy işlemi başlatıldıktan hemen sonra kapandı. Port $Port kullanılabilirliğini ve Node.js kurulumunu kontrol edin." }
    }
    throw "Proxy health kontrolü zaman aşımına uğradı (port $Port)."
}

function Get-SafeErrorText($ErrorRecord) {
    $exception = $ErrorRecord.Exception
    if ($null -eq $exception) { return "Ayrıntı alınamadı." }
    $message = [string]$exception.Message
    foreach ($secret in @($env:DIYANET_USERNAME, $env:DIYANET_PASSWORD)) {
        if (-not [string]::IsNullOrEmpty([string]$secret)) {
            $message = $message.Replace([string]$secret, "[gizlendi]")
        }
    }
    $message = [regex]::Replace($message, "(?i)Bearer\s+[A-Za-z0-9._~+/-]+=*", "Bearer [gizlendi]")
    $message = [regex]::Replace($message, "(?i)(password|access.?token|refresh.?token)\s*[:=]\s*[^\s,;]+", '$1=[gizlendi]')
    return ("{0}: {1}" -f $exception.GetType().Name, $message)
}

function Get-SafeApiDetail($JsonBody) {
    $detail = Get-Field $JsonBody @("message", "title", "detail", "error_description", "error", "code")
    if ($detail -isnot [string]) { return "Yanıt gövdesi ayrıntısı gizli tutuldu." }
    $detail = [string]$detail
    foreach ($secret in @($env:DIYANET_USERNAME, $env:DIYANET_PASSWORD)) {
        if (-not [string]::IsNullOrEmpty([string]$secret)) { $detail = $detail.Replace([string]$secret, "[gizlendi]") }
    }
    $detail = [regex]::Replace($detail, "(?i)Bearer\s+[A-Za-z0-9._~+/-]+=*", "Bearer [gizlendi]")
    $detail = [regex]::Replace($detail, "(?i)(password|access.?token|refresh.?token)\s*[:=]\s*[^\s,;]+", '$1=[gizlendi]')
    if ($detail.Length -gt 240) { $detail = $detail.Substring(0, 240) }
    return $detail
}

function Get-HttpHeaderValue($Headers, [string]$Name) {
    if ($null -eq $Headers) { return $null }
    $values = $null
    if ($Headers.TryGetValues($Name, [ref]$values)) {
        return [string]::Join(", ", [string[]]$values)
    }
    return $null
}

function Test-RetryableTransportError($ErrorRecord) {
    $exception = $ErrorRecord.Exception
    while ($null -ne $exception) {
        if (($exception -is [System.Net.Http.HttpRequestException]) -or
            ($exception -is [System.Threading.Tasks.TaskCanceledException]) -or
            ($exception -is [System.TimeoutException])) { return $true }
        $exception = $exception.InnerException
    }
    return $false
}

function Write-DiyanetResponseDiagnostics([string]$Label, $Result) {
    Write-Host ("{0}: HTTP {1}; istek URI: {2}; yanıt URI: {3}" -f $Label, $Result.StatusCode, $Result.RequestUri, $Result.ResponseUri) -ForegroundColor DarkCyan
    if (-not [string]::IsNullOrWhiteSpace([string]$Result.RequestContentType) -or
        -not [string]::IsNullOrWhiteSpace([string]$Result.ResponseContentType)) {
        Write-Host ("{0}: istek Content-Type={1}; yanıt Content-Type={2}" -f $Label, $Result.RequestContentType, $Result.ResponseContentType) -ForegroundColor DarkCyan
    }
    if ($null -ne $Result.SafeHeaders -and $Result.SafeHeaders.Count -gt 0) {
        Write-Host ("{0}: güvenli yanıt başlıkları: {1}" -f $Label, (ConvertTo-Json -InputObject $Result.SafeHeaders -Compress)) -ForegroundColor DarkCyan
    }
}

function Invoke-DiyanetRequest {
    param(
        [System.Net.Http.HttpClient]$Client,
        [ValidateSet("GET", "POST")][string]$Method,
        [string]$Path,
        [string]$AccessToken,
        [string]$JsonBody
    )
    $uri = [Uri]::new(($env:DIYANET_BASE_URL.TrimEnd("/") + $Path))
    $retryAllowed = ($Method -eq "GET")
    for ($attempt = 0; $attempt -le 2; $attempt++) {
        $request = $null
        $response = $null
        try {
            $httpMethod = if ($Method -eq "POST") { [System.Net.Http.HttpMethod]::Post } else { [System.Net.Http.HttpMethod]::Get }
            $request = New-Object -TypeName System.Net.Http.HttpRequestMessage -ArgumentList @($httpMethod, $uri)
            if (-not [string]::IsNullOrWhiteSpace($AccessToken)) {
                $null = $request.Headers.TryAddWithoutValidation("Authorization", "Bearer $AccessToken")
            }
            if ($Method -eq "POST") {
                $request.Content = New-Object -TypeName System.Net.Http.StringContent -ArgumentList @($JsonBody, [Text.Encoding]::UTF8, "application/json")
            }
            $response = $Client.SendAsync($request).GetAwaiter().GetResult()
            $status = [int]$response.StatusCode
            $content = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            $json = $null
            if (-not [string]::IsNullOrWhiteSpace($content)) {
                try { $json = ConvertFrom-Json -InputObject $content } catch { $json = $null }
            }
            if ($retryAllowed -and $status -in @(502, 503, 504) -and $attempt -lt 2) {
                Write-Host ("Diyanet GET HTTP {0}; sınırlı tekrar {1}/2..." -f $status, ($attempt + 1)) -ForegroundColor Yellow
                Start-Sleep -Milliseconds (300 * ($attempt + 1))
                continue
            }
            $safeHeaders = [ordered]@{}
            foreach ($headerName in @("Server", "Via", "Location", "Date", "X-Request-Id", "X-Correlation-Id", "Traceparent")) {
                $headerValue = Get-HttpHeaderValue $response.Headers $headerName
                if ([string]::IsNullOrWhiteSpace($headerValue)) {
                    $headerValue = Get-HttpHeaderValue $response.Content.Headers $headerName
                }
                if (-not [string]::IsNullOrWhiteSpace($headerValue)) {
                    foreach ($secret in @($env:DIYANET_USERNAME, $env:DIYANET_PASSWORD)) {
                        if (-not [string]::IsNullOrEmpty([string]$secret)) { $headerValue = $headerValue.Replace([string]$secret, "[gizlendi]") }
                    }
                    $headerValue = [regex]::Replace($headerValue, "(?i)Bearer\s+[A-Za-z0-9._~+/-]+=*", "Bearer [gizlendi]")
                    $headerValue = [regex]::Replace($headerValue, "(?i)(token|key|password|secret)\s*[:=]\s*[^\s,;]+", '$1=[gizlendi]')
                    if ($headerValue.Length -gt 240) { $headerValue = $headerValue.Substring(0, 240) }
                    $safeHeaders[$headerName] = $headerValue
                }
            }
            return [pscustomobject]@{
                StatusCode = $status
                IsSuccess = ($status -ge 200 -and $status -lt 300)
                Json = $json
                SafeDetail = Get-SafeApiDetail $json
                RequestUri = $request.RequestUri.AbsoluteUri
                ResponseUri = if ($null -ne $response.RequestMessage -and $null -ne $response.RequestMessage.RequestUri) { $response.RequestMessage.RequestUri.AbsoluteUri } else { $null }
                RequestContentType = if ($null -ne $request.Content) { $request.Content.Headers.ContentType.ToString() } else { $null }
                ResponseContentType = if ($null -ne $response.Content.Headers.ContentType) { $response.Content.Headers.ContentType.ToString() } else { $null }
                SafeHeaders = $safeHeaders
                TransportError = $null
            }
        } catch {
            $safeText = Get-SafeErrorText $_
            if ($retryAllowed -and $attempt -lt 2 -and (Test-RetryableTransportError $_)) {
                Write-Host ("Diyanet GET taşıma hatası; sınırlı tekrar {0}/2 ({1})..." -f ($attempt + 1), $safeText) -ForegroundColor Yellow
                Start-Sleep -Milliseconds (300 * ($attempt + 1))
                continue
            }
            return [pscustomobject]@{
                StatusCode = if ($null -ne $response) { [int]$response.StatusCode } else { 0 }
                IsSuccess = $false
                Json = $null
                SafeDetail = $null
                RequestUri = if ($null -ne $request) { $request.RequestUri.AbsoluteUri } else { $uri.AbsoluteUri }
                ResponseUri = if ($null -ne $response -and $null -ne $response.RequestMessage) { $response.RequestMessage.RequestUri.AbsoluteUri } else { $null }
                RequestContentType = if ($null -ne $request -and $null -ne $request.Content) { $request.Content.Headers.ContentType.ToString() } else { $null }
                ResponseContentType = if ($null -ne $response -and $null -ne $response.Content.Headers.ContentType) { $response.Content.Headers.ContentType.ToString() } else { $null }
                SafeHeaders = [ordered]@{}
                TransportError = $safeText
            }
        } finally {
            if ($null -ne $response) { $response.Dispose() }
            if ($null -ne $request) { $request.Dispose() }
        }
    }
}

try {
    $stage = "PowerShell ve Node.js kontrolü"
    Write-Host "[1/6] PowerShell hostu ve Node.js kontrol ediliyor..." -ForegroundColor Cyan
    if ($PSVersionTable.PSVersion.Major -lt 5 -or ($PSVersionTable.PSVersion.Major -eq 5 -and $PSVersionTable.PSVersion.Minor -lt 1)) {
        throw "Windows PowerShell 5.1 veya üzeri gerekir."
    }
    $nodeCommand = Get-Command node -ErrorAction Stop
    $nodeVersionText = (& node --version 2>$null) -replace '^v', ''
    $nodeVersion = [version]$nodeVersionText
    if ($nodeVersion.Major -lt 20) { throw "Node.js 20 veya üzeri gerekir; yüklü sürüm: $nodeVersionText" }
    Write-Host ("Node.js bulundu: {0} (v{1})" -f $nodeCommand.Source, $nodeVersionText)

    $stage = "Port seçimi"
    Write-Host "[2/6] Boş yerel port seçiliyor; mevcut backend süreci durdurulmayacak..." -ForegroundColor Cyan
    $Port = Find-AvailablePort -StartingPort $Port
    Write-Host ("Bu doğrulama için port {0} kullanılacak." -f $Port)

    $stage = "Güvenli Diyanet kimlik girişi"
    Write-Host ("[3/6] Diyanet hesabı isteniyor (host: {0}; kullanıcı etkileşimi: {1})..." -f $Host.Name, [Environment]::UserInteractive) -ForegroundColor Cyan
    if ($UseCredentialDialog) {
        Write-Host "Get-Credential çağrılıyor. ConsoleHost'ta ayrı pencere yerine terminal/host girişi gösterilebilir; bu aşamada parola görüntülenmez." -ForegroundColor Yellow
        try {
            $credential = Get-Credential -Message "Diyanet Awqat Salah hesabı. Bilgiler dosyaya veya loga yazılmaz."
        } catch {
            Write-Host "Get-Credential hata verdi; güvenli terminal girişi kullanılacak." -ForegroundColor Yellow
        } finally {
            Write-Host "Get-Credential çağrısı tamamlandı." -ForegroundColor Cyan
        }
    }
    if ($null -eq $credential) {
        Write-Host "Şimdi kullanıcı adını terminale, ardından şifreyi yankılanmayan güvenli girişe yazın. Ayrı pencere gerekmez." -ForegroundColor Yellow
        $username = Read-Host "Diyanet kullanıcı adı"
        $securePassword = Read-Host "Diyanet şifresi" -AsSecureString
        if ([string]::IsNullOrWhiteSpace($username) -or $null -eq $securePassword -or $securePassword.Length -eq 0) {
            throw "Kullanıcı adı veya şifre girilmedi."
        }
        $credential = New-Object System.Management.Automation.PSCredential($username, $securePassword)
    }
    if ([string]::IsNullOrWhiteSpace($credential.UserName) -or $null -eq $credential.Password -or $credential.Password.Length -eq 0) {
        throw "Kullanıcı adı veya şifre girilmedi."
    }
    $plainPassword = [System.Net.NetworkCredential]::new("", $credential.Password).Password

    # Credentials live only in process environment and are removed from this
    # PowerShell process in finally; the child proxy receives its own copy.
    $env:DIYANET_BASE_URL = "https://awqatsalah.diyanet.gov.tr"
    $env:DIYANET_USERNAME = $credential.UserName
    $env:DIYANET_PASSWORD = $plainPassword
    $env:DIYANET_COUNTRY_ID = ""
    $env:DIYANET_DIAGNOSTICS = "1"
    $env:HOST = "0.0.0.0"
    $env:PORT = [string]$Port
    $env:NODE_ENV = "development"

    $stage = "Diyanet ana adres erişimi"
    Write-Host "[4/8] Diyanet ana adresi ve DNS/TLS/HTTP erişimi test ediliyor..." -ForegroundColor Cyan
    Add-Type -AssemblyName System.Net.Http
    $httpHandler = New-Object System.Net.Http.HttpClientHandler
    $httpHandler.AllowAutoRedirect = $false
    $httpClient = New-Object -TypeName System.Net.Http.HttpClient -ArgumentList $httpHandler
    $httpClient.Timeout = [TimeSpan]::FromSeconds(15)
    $baseCheck = Invoke-DiyanetRequest -Client $httpClient -Method GET -Path "/" -AccessToken "" -JsonBody ""
    Write-DiyanetResponseDiagnostics "Diyanet ana adres" $baseCheck
    if ($baseCheck.StatusCode -eq 0) {
        Write-Host ("Ana adres taşıma hatası: {0}" -f $baseCheck.TransportError) -ForegroundColor Red
        throw "Diyanet ana adresine DNS/TLS/ağ bağlantısı kurulamadı."
    }
    Write-Host ("Ana adres HTTP {0}" -f $baseCheck.StatusCode) -ForegroundColor $(if ($baseCheck.StatusCode -lt 500) { "Green" } else { "Yellow" })

    $stage = "Diyanet /Auth/Login kimlik doğrulaması"
    Write-Host "[5/8] POST $($env:DIYANET_BASE_URL)/Auth/Login (application/json) doğrudan Diyanet'e gönderiliyor..." -ForegroundColor Cyan
    $loginJson = ConvertTo-Json -InputObject @{ email = $credential.UserName; password = $plainPassword } -Compress
    $loginResult = Invoke-DiyanetRequest -Client $httpClient -Method POST -Path "/Auth/Login" -AccessToken "" -JsonBody $loginJson
    $loginJson = $null
    Write-DiyanetResponseDiagnostics "/Auth/Login" $loginResult
    if ($loginResult.StatusCode -eq 0) {
        Write-Host ("/Auth/Login taşıma hatası: {0}" -f $loginResult.TransportError) -ForegroundColor Red
        $accessToken = ""
    } elseif ($loginResult.IsSuccess) {
        Write-Host ("/Auth/Login HTTP {0}; kimlik doğrulama yanıtı başarılı." -f $loginResult.StatusCode) -ForegroundColor Green
        $loginData = Get-ResponseData $loginResult.Json
        $accessToken = [string](Get-Field $loginData @("accessToken", "token", "jwt"))
        if ([string]::IsNullOrWhiteSpace($accessToken)) {
            Write-Host "Login gövdesinde beklenen access-token alanı bulunamadı; token içeriği yazdırılmadı." -ForegroundColor Red
            $accessToken = ""
        } else {
            Write-Host "Diyanet kimlik doğrulaması başarılı; token değeri gösterilmiyor." -ForegroundColor Green
        }
    } else {
        Write-Host ("/Auth/Login HTTP {0}; güvenli ayrıntı: {1}" -f $loginResult.StatusCode, $loginResult.SafeDetail) -ForegroundColor Red
        if ($loginResult.StatusCode -eq 404) {
            Write-Host "HTTP 404 endpoint/yol bulunamadığını gösterir; tek başına kullanıcı adı veya şifre hatası değildir." -ForegroundColor Yellow
        }
        throw "Diyanet login başarısız; token alınmadığı için ülke listesi uçları çağrılmadı."
    }

    if ([string]::IsNullOrWhiteSpace($accessToken)) {
        throw "Login yanıtında kullanılabilir token bulunmadı; token olmadan ülke listesi çağrılmayacak."
    }

    $stage = "Diyanet /api/Place/Countries country ID sorgusu"
    Write-Host "[6/8] Login tokenı ile GET /api/Place/Countries deneniyor..." -ForegroundColor Cyan
    $countriesV1 = Invoke-DiyanetRequest -Client $httpClient -Method GET -Path "/api/Place/Countries" -AccessToken $accessToken -JsonBody ""
    if ($countriesV1.StatusCode -eq 0) { Write-Host ("/api/Place/Countries ağ hatası: {0}" -f $countriesV1.TransportError) -ForegroundColor Red }
    elseif ($countriesV1.IsSuccess) { Write-Host ("/api/Place/Countries HTTP {0}; erişim başarılı." -f $countriesV1.StatusCode) -ForegroundColor Green }
    else { Write-Host ("/api/Place/Countries HTTP {0}; güvenli ayrıntı: {1}" -f $countriesV1.StatusCode, $countriesV1.SafeDetail) -ForegroundColor Red }

    Write-Host "Login tokenı ile GET /api/v2/Place/Countries (backend'in kullandığı uç) deneniyor..." -ForegroundColor Cyan
    $countriesV2 = Invoke-DiyanetRequest -Client $httpClient -Method GET -Path "/api/v2/Place/Countries" -AccessToken $accessToken -JsonBody ""
    if ($countriesV2.StatusCode -eq 0) { Write-Host ("/api/v2/Place/Countries ağ hatası: {0}" -f $countriesV2.TransportError) -ForegroundColor Red }
    elseif ($countriesV2.IsSuccess) { Write-Host ("/api/v2/Place/Countries HTTP {0}; erişim başarılı." -f $countriesV2.StatusCode) -ForegroundColor Green }
    else { Write-Host ("/api/v2/Place/Countries HTTP {0}; güvenli ayrıntı: {1}" -f $countriesV2.StatusCode, $countriesV2.SafeDetail) -ForegroundColor Red }
    if (-not $loginResult.IsSuccess -or [string]::IsNullOrWhiteSpace($accessToken)) {
        throw "Diyanet kimlik doğrulaması başarısız olduğundan Türkiye ID'si güvenilir biçimde alınamaz."
    }
    if ($countriesV1.StatusCode -eq 0 -or -not $countriesV1.IsSuccess) { throw "Diyanet v1 /api/Place/Countries isteği başarısız; HTTP durumu yukarıda gösterildi." }
    if ($countriesV2.StatusCode -eq 0 -or -not $countriesV2.IsSuccess) { throw "Diyanet v2 /api/v2/Place/Countries isteği başarısız; HTTP durumu yukarıda gösterildi." }
    Write-SafeArraySchema "/api/Place/Countries v1" $countriesV1.Json
    Write-SafeArraySchema "/api/v2/Place/Countries v2" $countriesV2.Json
    $countries = @(Get-ResponseData $countriesV2.Json)
    $country = $countries | Where-Object {
        $code = Get-Field $_ @("iso", "code", "countryCode", "isoCode", "iso2", "alpha2")
        $name = [string](Get-Field $_ @("name", "text", "title", "countryName", "englishName"))
        $normalizedName = $name.Trim().ToLowerInvariant()
        (($null -ne $code -and ([string]$code).Trim().ToUpperInvariant() -eq "TR") -or
            @("türkiye", "turkiye", "turkey", "republic of türkiye", "republic of turkey", "türkiye cumhuriyeti") -contains $normalizedName)
    } | Select-Object -First 1
    if ($null -eq $country) {
        throw "Diyanet yanıtlarında Türkiye/TR kaydı bulunamadı. Yalnızca alan adları ve JSON türleri gösterildi; yanıt değerleri yazdırılmadı."
    }
    $countryId = [string](Get-Field $country @("id", "countryId", "value"))
    if ([string]::IsNullOrWhiteSpace($countryId)) {
        Write-SafeCountrySchema "/api/v2/Place/Countries Türkiye kaydı" $country
        throw "Türkiye kaydında id/countryId/value alanı bulunamadı; ID tahmin edilmedi."
    }
    Write-Host ("Türkiye doğrulandı; resmi ülke ID: {0}" -f $countryId) -ForegroundColor Green

    $stage = "Diyanet Türkiye şehir/il listesi"
    Write-Host ("[7/10] Türkiye ID {0} ile şehir/il listeleri v1 ve v2'den birer kez alınıyor..." -f $countryId) -ForegroundColor Cyan
    $statesV1Result = Invoke-DiyanetRequest -Client $httpClient -Method GET -Path "/api/Place/States/$countryId" -AccessToken $accessToken -JsonBody ""
    $statesV2Result = Invoke-DiyanetRequest -Client $httpClient -Method GET -Path "/api/v2/Place/States/$countryId" -AccessToken $accessToken -JsonBody ""
    if (-not $statesV1Result.IsSuccess) { throw ("Diyanet v1 States sorgusu başarısız (HTTP {0}); Bursa ID'si alınmadı." -f $statesV1Result.StatusCode) }
    if (-not $statesV2Result.IsSuccess) { throw ("Diyanet v2 States sorgusu başarısız (HTTP {0}); Bursa ID'si alınmadı." -f $statesV2Result.StatusCode) }
    $statesV1 = @(Get-ResponseData $statesV1Result.Json)
    $statesV2 = @(Get-ResponseData $statesV2Result.Json)
    Write-SafeArraySchema "/api/Place/States/$countryId v1" $statesV1Result.Json
    Write-SafeArraySchema "/api/v2/Place/States/$countryId v2" $statesV2Result.Json
    Write-Host ("Şehir/il kayıt sayısı: v1={0}, v2={1}" -f $statesV1.Count, $statesV2.Count) -ForegroundColor Cyan
    $directBursa = $statesV2 | Where-Object {
        $name = [string](Get-Field $_ @("name", "stateName", "cityName", "text", "title", "englishName"))
        $name.Trim() -ieq "Bursa"
    } | Select-Object -First 1
    if ($null -eq $directBursa) {
        throw "Doğrudan Diyanet v2 şehir listesinde Bursa bulunamadı. V1/v2 kayıt sayısı ve alan/tür şeması yukarıda; yanıt değerleri yazdırılmadı."
    }
    $directBursaId = [string](Get-Field $directBursa @("id", "stateId", "cityId", "value"))
    if ([string]::IsNullOrWhiteSpace($directBursaId)) {
        Write-Host ("Diyanet v2 Bursa kayıt şeması: {0}" -f (Get-SafeObjectSchema $directBursa)) -ForegroundColor Yellow
        throw "Doğrudan Diyanet Bursa kaydında ID alanı bulunamadı; ID tahmin edilmedi."
    }
    Write-Host ("Diyanet v2 Bursa il kaydı doğrulandı; il ID: {0}" -f $directBursaId) -ForegroundColor Green

    $loginResult = $null
    $loginData = $null
    $accessToken = $null
    $countriesV1 = $null
    $countriesV2 = $null
    $stage = "Yerel proxy country endpoint doğrulaması"
    Write-Host "[8/10] Doğrulanmış ülke ID'siyle yerel backend başlatılıyor ve bağlantısı kontrol ediliyor..." -ForegroundColor Cyan
    $env:DIYANET_COUNTRY_ID = $countryId
    $sourcePath = Join-Path $backendDirectory "src\server.js"
    $sourceHash = (Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash
    $proxy = Start-Proxy
    Write-Host ("Yeni Node süreci PID {0}; çalıştırılan kaynak: {1}; SHA256: {2}" -f $proxy.Id, $sourcePath, $sourceHash) -ForegroundColor Cyan
    Wait-Proxy -ProcessId $proxy.Id
    Write-Host "Yerel proxy health: HTTP 200 (status=ok)." -ForegroundColor Green
    $proxyCountries = @(Invoke-RestMethod "http://127.0.0.1:$Port/v1/locations/countries" -TimeoutSec 40)
    Write-Host ("Proxy /v1/locations/countries HTTP 200; {0} ülke kaydı." -f $proxyCountries.Count) -ForegroundColor Green

    $stage = "Bursa şehir ve ilçe sorgusu"
    Write-Host "[9/10] Backend'in dinamik şehir listesi ve Bursa ilçeleri doğrulanıyor..." -ForegroundColor Cyan
    $cityResponse = Invoke-WebRequest "http://127.0.0.1:$Port/v1/locations/cities" -UseBasicParsing -TimeoutSec 40
    $cities = @(ConvertFrom-Json -InputObject $cityResponse.Content)
    $upstreamProvinceCount = [string]$cityResponse.Headers["X-Diyanet-States-Upstream-Count"]
    $normalizedProvinceCount = [string]$cityResponse.Headers["X-Proxy-States-Normalized-Count"]
    if ([string]::IsNullOrWhiteSpace($upstreamProvinceCount)) { $upstreamProvinceCount = "tanı kapalı" }
    if ([string]::IsNullOrWhiteSpace($normalizedProvinceCount)) { $normalizedProvinceCount = "tanı kapalı" }
    Write-Host ("Şehir kayıt sayıları: Diyanet upstream={0}; normalize={1}; HTTP JSON={2}" -f $upstreamProvinceCount, $normalizedProvinceCount, $cities.Count) -ForegroundColor Cyan
    $city = $cities | Where-Object {
        $name = [string](Get-Field $_ @("name", "text", "title", "stateName", "cityName", "englishName"))
        $name.Trim() -ieq "Bursa"
    } | Select-Object -First 1
    if ($null -eq $city) {
        Write-Host ("Backend şehir kaydı şeması: {0}" -f (Get-SafeObjectSchema ($cities | Select-Object -First 1))) -ForegroundColor Yellow
        throw "Backend'in v2 şehir listesinde Bursa bulunamadı; doğrudan v2 listesinde Bursa ID $directBursaId doğrulanmıştı."
    }
    $cityId = [string](Get-Field $city @("id", "cityId", "stateId"))
    if ([string]::IsNullOrWhiteSpace($cityId)) { throw "Bursa kaydında ID alanı yok." }
    if ($cityId -ne $directBursaId) { throw "Backend Bursa ID'si doğrudan Diyanet v2 yanıtındaki ID ile eşleşmiyor." }
    Write-Host ("Doğrudan Diyanet v2 ve backend Bursa ID eşleşmesi doğrulandı: {0}" -f $cityId) -ForegroundColor Green
    $districts = @(Invoke-RestMethod "http://127.0.0.1:$Port/v1/locations/cities/$cityId/districts" -TimeoutSec 40)
    $district = $districts | Where-Object {
        $name = [string](Get-Field $_ @("name", "text", "title", "englishName"))
        $name.Trim() -ieq $BursaDistrict.Trim()
    } | Select-Object -First 1
    if ($null -eq $district) { throw ("Bursa ilçeleri arasında '{0}' bulunamadı." -f $BursaDistrict) }
    $districtId = [string](Get-Field $district @("id", "cityId", "value"))
    if ([string]::IsNullOrWhiteSpace($districtId)) { throw "İlçe kaydında ID alanı yok." }
    Write-Host ("İlçe doğrulandı: {0} (ID: {1})" -f $BursaDistrict, $districtId) -ForegroundColor Green

    $stage = "Bursa Osmangazi günlük namaz vakitleri"
    Write-Host "[10/10] Bugünün Diyanet namaz vakitleri sorgulanıyor..." -ForegroundColor Cyan
    $date = [DateTime]::Now.ToString("yyyy-MM-dd", [Globalization.CultureInfo]::InvariantCulture)
    $schedule = Invoke-RestMethod "http://127.0.0.1:$Port/v1/prayer-times/$districtId/daily?date=$date" -TimeoutSec 40
    if ($schedule.date -ne $date -or [string]$schedule.districtId -ne $districtId) {
        throw "Günlük vakit yanıtının ilçe/tarih eşleşmesi doğrulanamadı."
    }
    foreach ($field in @("imsak", "sunrise", "dhuhr", "asr", "maghrib", "isha")) {
        if ([string]$schedule.$field -notmatch '^\d{2}:\d{2}$') { throw ("Diyanet yanıtında '{0}' vakti yok veya biçimi geçersiz." -f $field) }
    }

    Write-Host ("Canlı Diyanet vakitleri doğrulandı ({0}, {1}):" -f $date, $BursaDistrict) -ForegroundColor Green
    $schedule | Select-Object date, imsak, sunrise, dhuhr, asr, maghrib, isha | Format-List
    Write-Host ("Doğrulama proxy'si çalışıyor: http://localhost:{0} (PID {1})" -f $Port, $proxy.Id) -ForegroundColor Green
    Write-Host ("Emülatör adresi: http://10.0.2.2:{0}/" -f $Port)
    if ($Port -ne 8080) { Write-Host ("Build: .\gradlew.bat :app:assembleDebug -PMUSLUMANIM_DEBUG_PRAYER_API_BASE_URL=http://10.0.2.2:{0}/" -f $Port) }
    Write-Host ("Proxy'yi durdurmak için: Stop-Process -Id {0}" -f $proxy.Id)
    $keepProxyRunning = $true
} catch {
    Write-Host ("[HATA] Aşama '{0}' başarısız." -f $stage) -ForegroundColor Red
    Write-Host (Get-SafeErrorText $_) -ForegroundColor Red
    Write-Host "Kimlik bilgileri, tokenlar ve HTTP yanıt gövdeleri hata çıktısına eklenmedi." -ForegroundColor Yellow
} finally {
    if (-not $keepProxyRunning -and $null -ne $proxy) {
        Stop-Process -Id $proxy.Id -Force -ErrorAction SilentlyContinue
    }
    $credential = $null
    $securePassword = $null
    $plainPassword = $null
    if ($null -ne $httpClient) { $httpClient.Dispose() }
    if ($null -ne $httpHandler) { $httpHandler.Dispose() }
    foreach ($name in $environmentNames) {
        $oldValue = $originalEnvironment[$name]
        if ($null -eq $oldValue) { Remove-Item ("Env:{0}" -f $name) -ErrorAction SilentlyContinue }
        else { Set-Item ("Env:{0}" -f $name) $oldValue }
    }
}
