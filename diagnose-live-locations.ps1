param(
    [Parameter(Mandatory = $true)][string]$CountryId,
    [Parameter(Mandatory = $true)][string]$StateId,
    [Parameter(Mandatory = $true)][string]$ExpectedDistrictName,
    [switch]$LoginOnly,
    [int]$ExistingProxyPort = 8080
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$baseUrl = 'https://awqatsalah.diyanet.gov.tr'
$backendDirectory = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$client = $null
$child = $null
$stdoutPath = $null
$stderrPath = $null
$credential = $null
$plainPassword = $null
$activeStage = 'başlangıç'
$script:lastSafeHttpDiagnostic = $null
$script:activeHttpHandler = $null
$environmentNames = @('DIYANET_BASE_URL', 'DIYANET_USERNAME', 'DIYANET_PASSWORD', 'DIYANET_COUNTRY_ID', 'DIYANET_DIAGNOSTICS', 'HOST', 'PORT', 'NODE_ENV')
$originalEnvironment = @{}
foreach ($name in $environmentNames) { $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }

function Get-Property($Object, [string[]]$Names) {
    if ($null -eq $Object) { return $null }
    foreach ($name in $Names) {
        $property = $Object.PSObject.Properties[$name]
        if ($null -ne $property -and $null -ne $property.Value) { return $property.Value }
    }
    return $null
}

function Get-Items($Value) {
    $current = $Value
    for ($index = 0; $index -lt 4 -and $null -ne $current -and -not ($current -is [System.Array]); $index++) {
        $next = Get-Property $current @('data', 'result', 'items')
        if ($null -eq $next) { break }
        $current = $next
    }
    if ($null -eq $current) { return }
    if ($current -is [System.Array]) { return $current }
    return $current
}

function Get-SafeShape($Value) {
    $items = @(Get-Items $Value)
    if ($items.Count -eq 0) { return '<empty>' }
    $first = $items[0]
    if ($null -eq $first) { return '<null>' }
    if ($first -isnot [System.Management.Automation.PSCustomObject]) { return $first.GetType().Name }
    $fields = @()
    foreach ($property in $first.PSObject.Properties) {
        $value = $property.Value
        $type = if ($null -eq $value) { 'null' } elseif ($value -is [System.Array]) { 'Array' } elseif ($value -is [System.Management.Automation.PSCustomObject]) { 'Object' } else { $value.GetType().Name }
        $fields += ('{0}:{1}' -f $property.Name, $type)
    }
    return ($fields -join ', ')
}

function Get-HttpResult {
    param([System.Net.Http.HttpClient]$HttpClient, [string]$Method, [string]$Uri, [string]$AccessToken, [string]$Body)
    $request = $null
    $response = $null
    $requestStep = 'create-request'
    $safeEndpoint = Get-SafeEndpoint $Uri
    $cookieCountBeforeSend = 0
    try {
        $httpMethod = if ($Method -eq 'POST') { [System.Net.Http.HttpMethod]::Post } else { [System.Net.Http.HttpMethod]::Get }
        $request = New-Object -TypeName System.Net.Http.HttpRequestMessage -ArgumentList @($httpMethod, [Uri]$Uri)
        $requestStep = 'set-headers-and-content'
        if (-not [string]::IsNullOrWhiteSpace($AccessToken)) { $null = $request.Headers.TryAddWithoutValidation('Authorization', "Bearer $AccessToken") }
        # Diyanet login contract: username is sent only as JSON `email`, password as `password`.
        if ($Method -eq 'POST') { $request.Content = New-Object -TypeName System.Net.Http.StringContent -ArgumentList @($Body, [Text.Encoding]::UTF8, 'application/json') }
        if ($script:activeHttpHandler -and $script:activeHttpHandler.UseCookies -and $null -ne $script:activeHttpHandler.CookieContainer) {
            $cookieCountBeforeSend = $script:activeHttpHandler.CookieContainer.GetCookies($request.RequestUri).Count
        }
        $requestStep = 'send-http-request'
        $response = $HttpClient.SendAsync($request).GetAwaiter().GetResult()
        $requestStep = 'read-response'
        $content = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $json = $null
        $parseErrorType = $null
        if (-not [string]::IsNullOrWhiteSpace($content)) {
            try { $json = ConvertFrom-Json -InputObject $content }
            catch { $parseErrorType = $_.Exception.GetType().Name }
        }
        $requestStep = 'read-safe-diagnostic-headers'
        $safeHeaders = @{}
        foreach ($headerName in @('X-Proxy-Failure-Time', 'X-Proxy-Failure-Stage', 'X-Proxy-Error-Type', 'X-Diyanet-Upstream-Status', 'X-Diyanet-Endpoint')) {
            $values = $null
            if ($response.Headers.TryGetValues($headerName, [ref]$values)) { $safeHeaders[$headerName] = [string]::Join(', ', [string[]]$values) }
            elseif ($response.Content.Headers.TryGetValues($headerName, [ref]$values)) { $safeHeaders[$headerName] = [string]::Join(', ', [string[]]$values) }
        }
        foreach ($headerName in @('Server', 'Via')) {
            $values = $null
            if ($response.Headers.TryGetValues($headerName, [ref]$values)) {
                $headerText = [string]::Join(', ', [string[]]$values)
                if ($headerText.Length -gt 160) { $headerText = $headerText.Substring(0, 160) }
                $safeHeaders[$headerName] = $headerText
            }
        }
        $locationSummary = $null
        if ($null -ne $response.Headers.Location) { $locationSummary = Get-SafeUriSummary $response.Headers.Location.OriginalString $request.RequestUri.AbsoluteUri }
        $httpStatus = [int]$response.StatusCode
        $errorType = if ($httpStatus -ge 400) { 'HttpStatus' } else { $parseErrorType }
        $requestLengthMatches = $null
        if ($null -ne $request.Content) {
            $requestLengthMatches = ($request.Content.Headers.ContentLength -eq [Text.Encoding]::UTF8.GetByteCount($Body))
        }
        $contentType = if ($null -ne $response.Content.Headers.ContentType) { $response.Content.Headers.ContentType.MediaType } else { '' }
        $responseClass = Get-ResponseClass $httpStatus $contentType $content
        $jsonDiagnostic = Get-SafeJsonDiagnostic $json $httpStatus
        $cookieCount = 0
        if ($script:activeHttpHandler -and $script:activeHttpHandler.UseCookies -and $null -ne $script:activeHttpHandler.CookieContainer) {
            $cookieCount = $script:activeHttpHandler.CookieContainer.GetCookies($request.RequestUri).Count
        }
        $script:lastSafeHttpDiagnostic = [pscustomobject]@{
            Stage = $activeStage; Endpoint = $safeEndpoint; Status = $httpStatus
            RequestStep = $requestStep; ErrorType = $errorType; Method = $Method
            RequestUri = Get-SafeUriSummary $request.RequestUri.AbsoluteUri
            ResponseUri = if ($null -ne $response.RequestMessage -and $null -ne $response.RequestMessage.RequestUri) { Get-SafeUriSummary $response.RequestMessage.RequestUri.AbsoluteUri } else { 'unavailable' }
            RequestContentType = if ($null -ne $request.Content) { $request.Content.Headers.ContentType.ToString() } else { $null }
            ResponseContentType = if ($null -ne $response.Content.Headers.ContentType) { $response.Content.Headers.ContentType.ToString() } else { $null }
            RedirectLocation = $locationSummary; RedirectFollowed = $false
            Server = $safeHeaders['Server']; Via = $safeHeaders['Via']; ResponseClass = $responseClass
            RequestVersion = $request.Version.ToString(); AcceptSet = ($request.Headers.Accept.Count -gt 0)
            UserAgentSet = ($request.Headers.UserAgent.Count -gt 0); ContentLengthMatchesUtf8 = $requestLengthMatches
            CookieCount = $cookieCount; CookieCountBeforeSend = $cookieCountBeforeSend
            UseCookies = if ($script:activeHttpHandler) { $script:activeHttpHandler.UseCookies } else { $false }
            TlsSetting = if ($script:activeHttpHandler) { [string]$script:activeHttpHandler.SslProtocols } else { 'unknown' }
            JsonFieldNames = $jsonDiagnostic.FieldNames; SafeErrorCode = $jsonDiagnostic.SafeCode; SafeErrorCategory = $jsonDiagnostic.Category
        }
        return [pscustomobject]@{
            Status = $httpStatus
            Json = $json
            ErrorType = $errorType
            Headers = $safeHeaders
        }
    } catch {
        $chain = @()
        $exception = $_.Exception
        for ($depth = 0; $depth -lt 5 -and $null -ne $exception; $depth++) {
            $chain += $exception.GetType().Name
            $exception = $exception.InnerException
        }
        $typeChain = $chain -join ' -> '
        $status = if ($null -ne $response) { [int]$response.StatusCode } else { 0 }
        $script:lastSafeHttpDiagnostic = [pscustomobject]@{
            Stage = $activeStage; Endpoint = $safeEndpoint; Status = $status
            RequestStep = $requestStep; ErrorType = $typeChain; Method = $Method
            RequestUri = if ($null -ne $request) { Get-SafeUriSummary $request.RequestUri.AbsoluteUri } else { 'unavailable' }
            ResponseUri = if ($null -ne $response -and $null -ne $response.RequestMessage -and $null -ne $response.RequestMessage.RequestUri) { Get-SafeUriSummary $response.RequestMessage.RequestUri.AbsoluteUri } else { 'unavailable' }
            RequestContentType = if ($null -ne $request -and $null -ne $request.Content) { $request.Content.Headers.ContentType.MediaType } else { $null }
            ResponseContentType = if ($null -ne $response -and $null -ne $response.Content.Headers.ContentType) { $response.Content.Headers.ContentType.MediaType } else { $null }
            RedirectLocation = $null; RedirectFollowed = $false; Server = $null; Via = $null
        }
        return [pscustomobject]@{ Status = $status; Json = $null; ErrorType = $typeChain; Headers = $null }
    } finally {
        if ($null -ne $response) { $response.Dispose() }
        if ($null -ne $request) { $request.Dispose() }
    }
}

function Get-LocationId($Record) { Get-Property $Record @('id', 'stateId', 'cityId', 'value') }
function Get-LocationName($Record) { Get-Property $Record @('name', 'englishName', 'stateName', 'cityName', 'text', 'title') }

function Get-SafeEndpoint([string]$Uri) {
    try { $path = ([Uri]$Uri).AbsolutePath } catch { return 'unknown' }
    if ($path -eq '/Auth/Login') { return $path }
    if ($path -match '^/api/v2/Place/States/[^/]+$') { return '/api/v2/Place/States/{countryId}' }
    if ($path -match '^/api/Place/States/[^/]+$') { return '/api/Place/States/{countryId}' }
    if ($path -match '^/api/v2/Place/Cities/[^/]+$') { return '/api/v2/Place/Cities/{stateId}' }
    if ($path -match '^/api/Place/Cities/[^/]+$') { return '/api/Place/Cities/{stateId}' }
    if ($path -match '^/v1/locations/cities/[^/]+/districts$') { return '/v1/locations/cities/{stateId}/districts' }
    if ($path -eq '/v1/locations/cities' -or $path -eq '/health') { return $path }
    return 'unknown'
}

function Get-SafeUriSummary([string]$Uri, [string]$RelativeTo = '') {
    try {
        $target = if ($RelativeTo) { [Uri]::new([Uri]$RelativeTo, $Uri) } else { [Uri]$Uri }
        $authority = '{0}://{1}' -f $target.Scheme, $target.Host
        if (-not $target.IsDefaultPort) { $authority += ':' + $target.Port }
        $path = [regex]::Replace($target.AbsolutePath, '/[A-Za-z0-9._~-]{20,}', '/{redacted}')
        return $authority + $path
    } catch { return 'unavailable' }
}

function Get-ResponseClass([int]$Status, [string]$ContentType, [string]$Body) {
    if ($Status -lt 400) { return 'non-error-response' }
    if ($Body -match '(?is)(access denied|request rejected|request blocked|web application firewall|security policy|bot detection|captcha|incapsula|imperva|cloudflare challenge)') { return 'security-block-marker' }
    if ($ContentType -match '(?i)^application/(json|problem\+json)') { return 'json-error' }
    if ($ContentType -match '(?i)^text/html') {
        if ($Body -match '(?is)<title>\s*404\s*(not found)?\s*</title>|<center>\s*nginx(?:/[\d.]+)?\s*</center>') { return 'nginx-or-standard-html-404' }
        return 'html-404-unclassified'
    }
    return 'non-html-404-unclassified'
}

function Get-SafeJsonDiagnostic($Json, [int]$Status) {
    $fieldNames = @()
    $signals = @()
    $safeCode = 'unrecognized-or-absent'
    $categoryFromCode = $null
    $safeCodes = @{
        'NOT_FOUND' = 'route-or-resource-not-found'
        'RESOURCE_NOT_FOUND' = 'route-or-resource-not-found'
        'ROUTE_NOT_FOUND' = 'route-not-found'
        'ENDPOINT_NOT_FOUND' = 'route-not-found'
        'ACCESS_DENIED' = 'access-restriction'
        'IP_BLOCKED' = 'possible-ip-restriction'
        'SECURITY_BLOCK' = 'possible-security-block'
        'REQUEST_BLOCKED' = 'possible-security-block'
        'UNAUTHORIZED' = 'authorization-rejected'
        'FORBIDDEN' = 'authorization-rejected'
        'RATE_LIMITED' = 'rate-limit'
        'TOO_MANY_REQUESTS' = 'rate-limit'
        'INVALID_REQUEST' = 'request-validation'
        'BAD_REQUEST' = 'request-validation'
    }
    if ($null -ne $Json -and $Json -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in $Json.PSObject.Properties) {
            if ($property.Name -match '^[A-Za-z][A-Za-z0-9_]{0,39}$') { $fieldNames += $property.Name }
            $key = $property.Name.ToLowerInvariant()
            if ($key -in @('code', 'errorcode') -and $null -ne $property.Value) {
                $candidate = [string]$property.Value
                $normalized = $candidate.Trim().ToUpperInvariant()
                if ($normalized -match '^\d{3}$' -and [int]$normalized -ge 400 -and [int]$normalized -le 599) {
                    $safeCode = $normalized
                } elseif ($safeCodes.ContainsKey($normalized)) {
                    $safeCode = $normalized
                    $categoryFromCode = $safeCodes[$normalized]
                }
            }
            if ($key -in @('message', 'detail', 'title', 'error', 'description', 'code', 'errorcode') -and $property.Value -is [string]) {
                $signals += [string]$property.Value
            }
        }
    }
    $signalText = $signals -join ' '
    $category = if ($signalText -match '(?i)ip.{0,24}(block|den(y|ied)|restrict)|\b(blocked|firewall|security challenge|captcha|bot detection)\b') { 'possible-security-or-ip-restriction' }
        elseif ($signalText -match '(?i)rate.?limit|too many requests') { 'rate-limit' }
        elseif ($signalText -match '(?i)unauthori[sz]ed|forbidden|access denied|permission') { 'authorization-or-access-restriction' }
        elseif ($signalText -match '(?i)route|endpoint|resource.{0,12}not found|not found') { 'route-or-resource-not-found' }
        elseif ($null -ne $categoryFromCode) { $categoryFromCode }
        elseif ($Status -eq 404) { 'application-json-404-origin-indeterminate' }
        else { 'json-error-unclassified' }
    $fieldText = if ($fieldNames.Count -gt 0) { $fieldNames -join ',' } else { '<none-or-non-object>' }
    return [pscustomobject]@{ FieldNames = $fieldText; SafeCode = $safeCode; Category = $category }
}

function Write-DirectResult([string]$Label, $Result, [string]$ExpectedName = '') {
    if ($Result.Status -eq 0) { Write-Host ("{0}: transportErrorType={1}" -f $Label, $Result.ErrorType); return }
    if ($Result.Status -ge 400) { Write-Host ("{0}: HTTP {1}; response body suppressed." -f $Label, $Result.Status); return }
    $items = @(Get-Items $Result.Json)
    $match = $null
    if ($ExpectedName) { $match = $items | Where-Object { ([string](Get-LocationName $_)).Trim() -ieq $ExpectedName.Trim() } | Select-Object -First 1 }
    $foundText = if ($ExpectedName) { '; targetFound=' + ($null -ne $match) } else { '' }
    $idText = if ($null -ne $match) { '; targetId=' + (Get-LocationId $match) } else { '' }
    Write-Host ("{0}: HTTP {1}; count={2}; schema=[{3}]{4}{5}" -f $Label, $Result.Status, $items.Count, (Get-SafeShape $Result.Json), $foundText, $idText)
}

function Get-Header($Headers, [string]$Name) {
    if ($null -eq $Headers) { return $null }
    if ($Headers -is [System.Collections.IDictionary]) { return $Headers[$Name] }
    $values = $null
    if ($Headers.TryGetValues($Name, [ref]$values)) { return [string]::Join(', ', [string[]]$values) }
    return $null
}

function Invoke-LocalEndpoint([string]$Url, [string]$Label, [string]$ExpectedName = '') {
    $result = Get-HttpResult -HttpClient $client -Method GET -Uri $Url -AccessToken '' -Body ''
    if ($result.Status -eq 0) { Write-Host ("{0}: transportErrorType={1}" -f $Label, $result.ErrorType); return $result }
    $items = @(Get-Items $result.Json)
    if ($result.Status -ge 400) {
        $code = Get-Property $result.Json @('code')
        $codeText = if ($code -is [string]) { '; code=' + $code } else { '' }
        $timestamp = Get-Header $result.Headers 'X-Proxy-Failure-Time'
        $stage = Get-Header $result.Headers 'X-Proxy-Failure-Stage'
        $errorType = Get-Header $result.Headers 'X-Proxy-Error-Type'
        $upstreamStatus = Get-Header $result.Headers 'X-Diyanet-Upstream-Status'
        $endpoint = Get-Header $result.Headers 'X-Diyanet-Endpoint'
        Write-Host ("{0}: HTTP {1}{2}; errorType={3}; upstreamStatus={4}; endpoint={5}; stage={6}; time={7}" -f $Label, $result.Status, $codeText, $errorType, $upstreamStatus, $endpoint, $stage, $timestamp)
        return $result
    }
    $match = $null
    if ($ExpectedName) { $match = $items | Where-Object { ([string](Get-LocationName $_)).Trim() -ieq $ExpectedName.Trim() } | Select-Object -First 1 }
    $foundText = if ($ExpectedName) { '; targetFound=' + ($null -ne $match) } else { '' }
    $idText = if ($null -ne $match) { '; targetId=' + (Get-LocationId $match) } else { '' }
    Write-Host ("{0}: HTTP {1}; count={2}; schema=[{3}]{4}{5}" -f $Label, $result.Status, $items.Count, (Get-SafeShape $result.Json), $foundText, $idText)
    return $result
}

try {
    $baseUri = [Uri]$baseUrl
    if ($baseUri.Scheme -ne 'https' -or $baseUri.Host -ne 'awqatsalah.diyanet.gov.tr' -or $baseUri.AbsolutePath -ne '/' -or $baseUri.Query -or $baseUri.Fragment) {
        throw 'Tanı API ana adresi resmî HTTPS kök adresi biçiminde değil.'
    }
    $baseUrl = $baseUri.GetLeftPart([UriPartial]::Authority).TrimEnd('/')
    Write-Host ("API base: scheme={0}; host={1}; path=/; environment override kullanılmıyor." -f $baseUri.Scheme, $baseUri.Host) -ForegroundColor DarkCyan
    $activeStage = 'Get-Credential'
    Write-Host '[1/5] Diyanet kimlik bilgileri güvenli girişle alınıyor.' -ForegroundColor Cyan
    $credential = Get-Credential -Message 'Diyanet Awqat Salah hesabı'
    if ($null -eq $credential) { throw 'Kimlik bilgisi girişi iptal edildi.' }
    if ([string]::IsNullOrWhiteSpace($credential.UserName) -or $null -eq $credential.Password -or $credential.Password.Length -eq 0) {
        throw 'Kullanıcı adı veya parola boş; HTTP isteği gönderilmedi.'
    }
    $plainPassword = [System.Net.NetworkCredential]::new('', $credential.Password).Password
    Add-Type -AssemblyName System.Net.Http
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = $false
    $script:activeHttpHandler = $handler
    $client = New-Object -TypeName System.Net.Http.HttpClient -ArgumentList $handler
    $client.Timeout = [TimeSpan]::FromSeconds(30)

    $activeStage = 'Diyanet POST /Auth/Login'
    Write-Host '[2/5] Diyanet login ve doğrudan v1/v2 yer listeleri sorgulanıyor.' -ForegroundColor Cyan
    $activeStage = 'legacy transport match GET / preflight'
    $preflight = Get-HttpResult -HttpClient $client -Method GET -Uri "$baseUrl/" -AccessToken '' -Body ''
    $preflightDiag = $script:lastSafeHttpDiagnostic
    Write-Host ("Legacy ön istek: GET /; HTTP {0}; aynı HttpClient; cookieEnabled={1}; cookieCount={2}; Server={3}; Via={4}" -f $preflight.Status, $preflightDiag.UseCookies, $preflightDiag.CookieCount, $preflightDiag.Server, $preflightDiag.Via) -ForegroundColor DarkCyan
    if ($preflight.Status -eq 0) { throw 'Eski taşıma akışındaki GET / preflight bağlantı hatası verdi; login gönderilmedi.' }
    $activeStage = 'Diyanet POST /Auth/Login'
    $loginBody = ConvertTo-Json -InputObject @{ email = $credential.UserName; password = $plainPassword } -Compress
    Write-Host ("Login JSON: email={0}, password={1}; alanlar ve türler doğrulandı; değerler gizli." -f $credential.UserName.GetType().Name, $plainPassword.GetType().Name) -ForegroundColor DarkCyan
    Write-Host 'Login isteği: POST /Auth/Login; Content-Type=application/json; charset=utf-8.' -ForegroundColor DarkCyan
    $loginUri = [Uri]::new(([Uri]::new($baseUrl)), 'Auth/Login').AbsoluteUri
    $login = Get-HttpResult -HttpClient $client -Method POST -Uri $loginUri -AccessToken '' -Body $loginBody
    $loginDiag = $script:lastSafeHttpDiagnostic
    Write-Host ("Login response: method={0}; requestURI={1}; responseURI={2}; status={3}; requestContentType={4}; responseContentType={5}; HTTP={6}; TLSSetting={7}; AcceptSet={8}; UserAgentSet={9}; ContentLengthMatchesUtf8={10}; cookieEnabled={11}; cookiesSent={12}; cookiesAfter={13}; redirectFollowed={14}; Location={15}; Server={16}; Via={17}; responseClass={18}; JSONfields={19}; safeErrorCode={20}; safeErrorCategory={21}" -f $loginDiag.Method, $loginDiag.RequestUri, $loginDiag.ResponseUri, $loginDiag.Status, $loginDiag.RequestContentType, $loginDiag.ResponseContentType, $loginDiag.RequestVersion, $loginDiag.TlsSetting, $loginDiag.AcceptSet, $loginDiag.UserAgentSet, $loginDiag.ContentLengthMatchesUtf8, $loginDiag.UseCookies, $loginDiag.CookieCountBeforeSend, $loginDiag.CookieCount, $loginDiag.RedirectFollowed, $loginDiag.RedirectLocation, $loginDiag.Server, $loginDiag.Via, $loginDiag.ResponseClass, $loginDiag.JsonFieldNames, $loginDiag.SafeErrorCode, $loginDiag.SafeErrorCategory) -ForegroundColor DarkCyan
    if ($login.Status -ne 200) { throw ("Diyanet login başarısız; HTTP {0}; hata türü {1}. Gövde gösterilmedi." -f $login.Status, $login.ErrorType) }
    $loginData = Get-Property $login.Json @('data', 'result')
    if ($null -eq $loginData) { $loginData = $login.Json }
    $token = Get-Property $loginData @('accessToken', 'token', 'jwt')
    if ($token -isnot [string] -or [string]::IsNullOrWhiteSpace($token)) {
        $script:lastSafeHttpDiagnostic.RequestStep = 'parse-login-token-fields'
        $script:lastSafeHttpDiagnostic.ErrorType = 'MissingTokenField'
        throw 'Login HTTP 200 döndü fakat token alanı doğrulanamadı; yanıt gövdesi gösterilmedi.'
    }
    $loginData = $null
    if ($LoginOnly) {
        Write-Host ("Tek login testi tamamlandı: HTTP {0}; authentication={1}; sonraki API endpointleri çağrılmadı." -f $login.Status, ($login.Status -eq 200)) -ForegroundColor Green
        return
    }

    $direct = @{}
    foreach ($version in @('v1', 'v2')) {
        $prefix = if ($version -eq 'v1') { '/api' } else { '/api/v2' }
        $statesPath = "$prefix/Place/States/$CountryId"
        $citiesPath = "$prefix/Place/Cities/$StateId"
        $activeStage = "Diyanet GET $statesPath"
        $direct["states_$version"] = Get-HttpResult -HttpClient $client -Method GET -Uri "$baseUrl$statesPath" -AccessToken $token -Body ''
        $activeStage = "Diyanet GET $citiesPath"
        $direct["districts_$version"] = Get-HttpResult -HttpClient $client -Method GET -Uri "$baseUrl$citiesPath" -AccessToken $token -Body ''
        Write-DirectResult "Diyanet $version $statesPath" $direct["states_$version"]
        Write-DirectResult "Diyanet $version $citiesPath" $direct["districts_$version"] $ExpectedDistrictName
    }
    $token = $null
    $login = $null
    $loginBody = $null

    $activeStage = 'mevcut yerel backend HTTP sorguları'
    Write-Host '[3/5] Var olan backend (8080) sorgulanıyor; süreç durdurulmayacak.' -ForegroundColor Cyan
    $null = Invoke-LocalEndpoint "http://127.0.0.1:$ExistingProxyPort/v1/locations/cities" 'Mevcut proxy şehirler'
    $null = Invoke-LocalEndpoint "http://127.0.0.1:$ExistingProxyPort/v1/locations/cities/$StateId/districts" 'Mevcut proxy ilçeler' $ExpectedDistrictName

    $activeStage = 'geçici tanı proxy başlatma'
    Write-Host '[4/5] Güncel kaynakla geçici tanı proxy kopyası boş bir portta başlatılıyor.' -ForegroundColor Cyan
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $listener.Start(); $probePort = $listener.LocalEndpoint.Port; $listener.Stop()
    $tempTag = [Guid]::NewGuid().ToString('N')
    $stdoutPath = Join-Path ([IO.Path]::GetTempPath()) "muslumanim-proxy-$tempTag.out.log"
    $stderrPath = Join-Path ([IO.Path]::GetTempPath()) "muslumanim-proxy-$tempTag.err.log"
    $env:DIYANET_BASE_URL = $baseUrl
    $env:DIYANET_USERNAME = $credential.UserName
    $env:DIYANET_PASSWORD = $plainPassword
    $env:DIYANET_COUNTRY_ID = $CountryId
    $env:DIYANET_DIAGNOSTICS = '1'
    $env:HOST = '127.0.0.1'
    $env:PORT = [string]$probePort
    $env:NODE_ENV = 'development'
    $sourcePath = Join-Path $backendDirectory 'src\server.js'
    $sourceHash = (Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash
    $child = Start-Process -FilePath 'node' -ArgumentList @('src/server.js') -WorkingDirectory $backendDirectory -PassThru -WindowStyle Hidden -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath
    Write-Host ("Tanı Node PID={0}; kaynak SHA256={1}; port={2}" -f $child.Id, $sourceHash, $probePort)
    $client.Dispose()
    $handler.Dispose()
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = $false
    $script:activeHttpHandler = $handler
    $client = New-Object -TypeName System.Net.Http.HttpClient -ArgumentList $handler
    $client.Timeout = [TimeSpan]::FromSeconds(30)
    $healthy = $false
    for ($i = 0; $i -lt 40; $i++) {
        $health = Get-HttpResult -HttpClient $client -Method GET -Uri "http://127.0.0.1:$probePort/health" -AccessToken '' -Body ''
        if ($health.Status -eq 200) { $healthy = $true; break }
        Start-Sleep -Milliseconds 250
    }
    if (-not $healthy) { throw 'Geçici tanı backend health kontrolü başarısız; var olan backend etkilenmedi.' }
    $activeStage = 'güncel kaynak proxy şehir sorgusu'
    $null = Invoke-LocalEndpoint "http://127.0.0.1:$probePort/v1/locations/cities" 'Güncel kaynak şehirler'
    $activeStage = 'güncel kaynak proxy ilçe sorgusu'
    $null = Invoke-LocalEndpoint "http://127.0.0.1:$probePort/v1/locations/cities/$StateId/districts" 'Güncel kaynak ilçeler' $ExpectedDistrictName

    Write-Host '[5/5] Güvenli hata logları okunuyor; gövde, parola ve token okunmuyor.' -ForegroundColor Cyan
    if (Test-Path -LiteralPath $stderrPath) {
        foreach ($line in (Get-Content -LiteralPath $stderrPath -ErrorAction SilentlyContinue)) {
            try {
                $entry = ConvertFrom-Json -InputObject $line
                if ($entry.event -eq 'proxy_upstream_failure') {
                    Write-Host ("Backend safe-log: timestamp={0}; route={1}; endpoint={2}; stage={3}; upstreamStatus={4}; errorType={5}" -f $entry.timestamp, $entry.route, $entry.endpoint, $entry.failureStage, $entry.upstreamStatus, $entry.errorType) -ForegroundColor Yellow
                }
            } catch { }
        }
    }
} catch {
    $exceptionTypes = @()
    $exception = $_.Exception
    for ($depth = 0; $depth -lt 5 -and $null -ne $exception; $depth++) {
        $exceptionTypes += $exception.GetType().Name
        $exception = $exception.InnerException
    }
    Write-Host ("Tanı durdu: aşama={0}; errorType={1}" -f $activeStage, ($exceptionTypes -join ' -> ')) -ForegroundColor Red
    if ($null -ne $script:lastSafeHttpDiagnostic) {
        $diag = $script:lastSafeHttpDiagnostic
        Write-Host ("Son HTTP adımı: method={0}; status={1}; endpoint={2}; requestURI={3}; responseURI={4}; işlem={5}; HTTP hata türü={6}; redirectFollowed={7}; Location={8}; Server={9}; Via={10}" -f $diag.Method, $diag.Status, $diag.Endpoint, $diag.RequestUri, $diag.ResponseUri, $diag.RequestStep, $diag.ErrorType, $diag.RedirectFollowed, $diag.RedirectLocation, $diag.Server, $diag.Via) -ForegroundColor Yellow
    }
    Write-Host 'Parola, token, Authorization başlığı ve yanıt gövdesi gösterilmedi.' -ForegroundColor Yellow
} finally {
    if ($null -ne $child) { Stop-Process -Id $child.Id -Force -ErrorAction SilentlyContinue }
    if ($null -ne $client) { $client.Dispose() }
    if ($null -ne $handler) { $handler.Dispose() }
    foreach ($path in @($stdoutPath, $stderrPath)) { if ($path -and (Test-Path -LiteralPath $path)) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue } }
    foreach ($name in $environmentNames) {
        $oldValue = $originalEnvironment[$name]
        if ($null -eq $oldValue) { Remove-Item ("Env:{0}" -f $name) -ErrorAction SilentlyContinue }
        else { Set-Item ("Env:{0}" -f $name) $oldValue }
    }
    $credential = $null; $plainPassword = $null; $token = $null; $loginBody = $null; $loginData = $null; $login = $null
}
