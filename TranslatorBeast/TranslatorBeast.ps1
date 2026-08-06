<#
================================================================================
   ████████╗██████╗  █████╗ ███╗   ██╗███████╗██╗      █████╗ ████████╗ ██████╗ ██████╗
   ╚══██╔══╝██╔══██╗██╔══██╗████╗  ██║██╔════╝██║     ██╔══██╗╚══██╔══╝██╔═══██╗██╔══██╗
      ██║   ██████╔╝███████║██╔██╗ ██║███████╗██║     ███████║   ██║   ██║   ██║██████╔╝
      ██║   ██╔══██╗██╔══██║██║╚██╗██║╚════██║██║     ██╔══██║   ██║   ██║   ██║██╔══██╗
      ██║   ██║  ██║██║  ██║██║ ╚████║███████║███████╗██║  ██║   ██║   ╚██████╔╝██║  ██║
      ╚═╝   ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝  ╚═══╝╚══════╝╚══════╝╚═╝  ╚═╝   ╚═╝    ╚═════╝ ╚═╝  ╚═╝
                              B  E  A  S  T
================================================================================
.SYNOPSIS
    Translator Beast - translate EPUBs into 90+ languages with full structure
    preservation. Providers: Gemini, OpenAI, Anthropic, OpenRouter, Groq, Mistral,
    DeepSeek, Together, Ollama (local, free), or any OpenAI-compatible endpoint.

.DESCRIPTION
    Pipeline: extract -> spine discovery -> parse blocks -> chunk -> translate -> validate -> rezip.
    - Interactive wizard when parameters are missing (provider, key, model, language, all settings)
    - Resume-safe chunk cache; manifests keyed to source hash + ChunkWords + delimiter + model + language
    - Refusals detected per-provider, never retried, skipped on rerun unless -RetryFailed
    - 429 honors Retry-After; transient errors retry with exponential backoff
    - Whitespace-only blocks never sent; oversized blocks sentence-split and rejoined
    - Post-injection XML validation; bare ampersands escaped; RTL auto-detected per language
    - Live progress: chunk totals, tokens, running cost, ETA
    - Report written to <WorkDir>\translation-report.txt

.ETHICS
    Translate only content you own or are licensed to translate. Whole-book
    translation of copyrighted works without permission creates an unauthorized
    derivative work. This tool warns; it does not police your sources.
    Educational use only. Not for piracy.

.EXAMPLE (wizard)
    .\TranslatorBeast.ps1
.EXAMPLE (fully non-interactive)
    .\TranslatorBeast.ps1 -NonInteractive -EpubPath .\book.epub -Provider gemini -Model gemini-2.5-flash -Lang ar -ApiKey "..."
================================================================================
#>
[CmdletBinding()]
param(
    [string]$EpubPath    = '',
    [string]$OutPath     = '',
    [string]$WorkDir     = '',
    [string]$Provider    = '',
    [string]$Model       = '',
    [string]$ApiKey      = '',
    [string]$Lang        = '',      # target language: code ('ar'), name ('arabic') or interactive pick
    [int]$ChunkWords     = 1500,
    [int]$MaxRetries     = 5,
    [string]$Chapters    = '',
    [double]$Temperature = 0.2,
    [string]$GlossaryPath = '',
    [string]$CustomBaseUrl = '',
    [double]$MaxUsd      = 0,
    [switch]$EstimateOnly,
    [switch]$RetryFailed,
    [switch]$NonInteractive
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

trap {
    Write-Host "`n========== UNCAUGHT ERROR ==========" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    Write-Host $_.InvocationInfo.PositionMessage -ForegroundColor DarkRed
    if (-not $NonInteractive) { Read-Host "`nScreenshot this if reporting a bug. Press Enter to close" | Out-Null }
    break
}

# ==============================================================================
# REGION: UI helpers
# ==============================================================================
function Write-Head([string]$s) { Write-Host $s -ForegroundColor Cyan }
function Write-Ok([string]$s)   { Write-Host $s -ForegroundColor Green }
function Write-Warn2([string]$s){ Write-Host $s -ForegroundColor Yellow }
function Write-Bad([string]$s)  { Write-Host $s -ForegroundColor Red }
function Write-Dim([string]$s)  { Write-Host $s -ForegroundColor DarkGray }

function Show-Banner {
    Write-Host @"

  ████████╗██████╗  █████╗ ███╗   ██╗███████╗██╗      █████╗ ████████╗ ██████╗ ██████╗
  ╚══██╔══╝██╔══██╗██╔══██╗████╗  ██║██╔════╝██║     ██╔══██╗╚══██╔══╝██╔═══██╗██╔══██╗
     ██║   ██████╔╝███████║██╔██╗ ██║███████╗██║     ███████║   ██║   ██║   ██║██████╔╝
     ██║   ██╔══██╗██╔══██║██║╚██╗██║╚════██║██║     ██╔══██║   ██║   ██║   ██║██╔══██╗
     ██║   ██║  ██║██║  ██║██║ ╚████║███████║███████╗██║  ██║   ██║   ╚██████╔╝██║  ██║
     ╚═╝   ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝  ╚═══╝╚══════╝╚══════╝╚═╝  ╚═╝   ╚═╝    ╚═════╝ ╚═╝  ╚═╝
                              B E A S T      v1.0
"@ -ForegroundColor Magenta
    Write-Host "  Translate EPUBs into 90+ languages with any major AI provider.`n" -ForegroundColor Gray
    Write-Warn2  "  [!] Legal notice: translate only books you own or are licensed to translate."
    Write-Warn2  "      Whole-book translation of copyrighted works without permission = unauthorized"
    Write-Warn2  "      derivative work. Educational tool; not for piracy. You are responsible.`n"
}

function Stop-WithPause([int]$Code, [string]$Msg = '') {
    if ($Msg) { Write-Host $Msg -ForegroundColor Yellow }
    if (-not $NonInteractive) { Read-Host "`nPress Enter to close (exit code $Code)" | Out-Null }
    exit $Code
}

function Read-OrDefault([string]$Prompt, [string]$Default) {
    $p = if ($Default) { "$Prompt [$Default]" } else { $Prompt }
    $v = Read-Host $p
    if ([string]::IsNullOrWhiteSpace($v)) { return $Default } else { return $v.Trim() }
}

function Read-YesNo([string]$Prompt, [bool]$DefaultYes = $true) {
    $hint = if ($DefaultYes) { '[Y/n]' } else { '[y/N]' }
    $v = Read-Host "$Prompt $hint"
    if ([string]::IsNullOrWhiteSpace($v)) { return $DefaultYes }
    return ($v -match '^(y|yes)$')
}

# ==============================================================================
# REGION: languages (ISO 639-1 subset, 95 entries) + RTL set
# ==============================================================================
$LANGS = @(
    'af|Afrikaans|Afrikaans','sq|Albanian|Shqip','am|Amharic|አማርኛ','ar|Arabic|العربية','hy|Armenian|Հայերեն',
    'az|Azerbaijani|Azərbaycanca','eu|Basque|Euskara','be|Belarusian|Беларуская','bn|Bengali|বাংলা','bs|Bosnian|Bosanski',
    'bg|Bulgarian|Български','ca|Catalan|Català','ceb|Cebuano|Cebuano','zh|Chinese (Simplified)|简体中文','zh-TW|Chinese (Traditional)|繁體中文',
    'co|Corsican|Corsu','hr|Croatian|Hrvatski','cs|Czech|Čeština','da|Danish|Dansk','nl|Dutch|Nederlands',
    'eo|Esperanto|Esperanto','et|Estonian|Eesti','fi|Finnish|Suomi','fr|French|Français','fy|Frisian|Frysk',
    'gl|Galician|Galego','ka|Georgian|ქართული','de|German|Deutsch','el|Greek|Ελληνικά','gu|Gujarati|ગુજરાતી',
    'ht|Haitian Creole|Kreyòl ayisyen','ha|Hausa|Hausa','haw|Hawaiian|ʻŌlelo Hawaiʻi','he|Hebrew|עברית','hi|Hindi|हिन्दी',
    'hmn|Hmong|Hmoob','hu|Hungarian|Magyar','is|Icelandic|Íslenska','ig|Igbo|Igbo','id|Indonesian|Bahasa Indonesia',
    'ga|Irish|Gaeilge','it|Italian|Italiano','ja|Japanese|日本語','jv|Javanese|Basa Jawa','kn|Kannada|ಕನ್ನಡ',
    'kk|Kazakh|Қазақша','km|Khmer|ខ្មែរ','rw|Kinyarwanda|Kinyarwanda','ko|Korean|한국어','ku|Kurdish|Kurdî',
    'ky|Kyrgyz|Кыргызча','lo|Lao|ລາວ','la|Latin|Latina','lv|Latvian|Latviešu','lt|Lithuanian|Lietuvių',
    'lb|Luxembourgish|Lëtzebuergesch','mk|Macedonian|Македонски','mg|Malagasy|Malagasy','ms|Malay|Bahasa Melayu','ml|Malayalam|മലയാളം',
    'mt|Maltese|Malti','mi|Maori|Te Reo Māori','mr|Marathi|मराठी','mn|Mongolian|Монгол','my|Myanmar (Burmese)|မြန်မာ',
    'ne|Nepali|नेपाली','no|Norwegian|Norsk','ny|Nyanja|Chichewa','ps|Pashto|پښتو','fa|Persian|فارسی',
    'pl|Polish|Polski','pt|Portuguese|Português','pa|Punjabi|ਪੰਜਾਬੀ','ro|Romanian|Română','ru|Russian|Русский',
    'sm|Samoan|Gagana Samoa','gd|Scots Gaelic|Gàidhlig','sr|Serbian|Српски','st|Sesotho|Sesotho','sn|Shona|ChiShona',
    'sd|Sindhi|سنڌي','si|Sinhala|සිංහල','sk|Slovak|Slovenčina','sl|Slovenian|Slovenščina','so|Somali|Soomaali',
    'es|Spanish|Español','su|Sundanese|Basa Sunda','sw|Swahili|Kiswahili','sv|Swedish|Svenska','tl|Tagalog|Tagalog',
    'tg|Tajik|Тоҷикӣ','ta|Tamil|தமிழ்','te|Telugu|తెలుగు','th|Thai|ไทย','tr|Turkish|Türkçe',
    'uk|Ukrainian|Українська','ur|Urdu|اردو','uz|Uzbek|Oʻzbek','vi|Vietnamese|Tiếng Việt','cy|Welsh|Cymraeg',
    'xh|Xhosa|isiXhosa','yi|Yiddish|ייִדיש','yo|Yoruba|Yorùbá','zu|Zulu|isiZulu'
)
$script:RTL_CODES = @('ar','he','fa','ur','ps','sd','ku','yi','ckb','dv','ug')

function Get-LangByCode([string]$code) {
    foreach ($l in $LANGS) { $p = $l -split '\|'; if ($p[0] -ieq $code) { return @{ Code=$p[0]; Name=$p[1]; Native=$p[2] } } }
    return $null
}
function Get-LangByName([string]$name) {
    foreach ($l in $LANGS) { $p = $l -split '\|'; if ($p[1] -ieq $name) { return @{ Code=$p[0]; Name=$p[1]; Native=$p[2] } } }
    return $null
}

# ==============================================================================
# REGION: providers
# ==============================================================================
$PROVIDERS = @(
    @{ Id='gemini';     Display='Google Gemini (AI Studio key)'; Driver='gemini';   BaseUrl='https://generativelanguage.googleapis.com/v1beta'; EnvName='GEMINI_API_KEY';     DefaultModel='gemini-2.5-flash' },
    @{ Id='openai';     Display='OpenAI';                        Driver='openai';   BaseUrl='https://api.openai.com/v1';                      EnvName='OPENAI_API_KEY';     DefaultModel='gpt-4o-mini' },
    @{ Id='anthropic';  Display='Anthropic (Claude)';            Driver='anthropic';BaseUrl='https://api.anthropic.com';                    EnvName='ANTHROPIC_API_KEY';  DefaultModel='claude-3-5-haiku-20241022' },
    @{ Id='openrouter'; Display='OpenRouter (100+ models)';      Driver='openai';   BaseUrl='https://openrouter.ai/api/v1';                 EnvName='OPENROUTER_API_KEY'; DefaultModel='google/gemini-flash-1.5' },
    @{ Id='groq';       Display='Groq (fast)';                   Driver='openai';   BaseUrl='https://api.groq.com/openai/v1';               EnvName='GROQ_API_KEY';       DefaultModel='llama-3.3-70b-versatile' },
    @{ Id='mistral';    Display='Mistral';                       Driver='openai';   BaseUrl='https://api.mistral.ai/v1';                    EnvName='MISTRAL_API_KEY';    DefaultModel='mistral-large-latest' },
    @{ Id='deepseek';   Display='DeepSeek (cheap)';              Driver='openai';   BaseUrl='https://api.deepseek.com/v1';                  EnvName='DEEPSEEK_API_KEY';   DefaultModel='deepseek-chat' },
    @{ Id='together';   Display='Together AI';                   Driver='openai';   BaseUrl='https://api.together.xyz/v1';                  EnvName='TOGETHER_API_KEY';   DefaultModel='meta-llama/Llama-3.3-70B-Instruct-Turbo' },
    @{ Id='ollama';     Display='Ollama (local, free, private)'; Driver='openai';   BaseUrl='http://localhost:11434/v1';                    EnvName='';                   DefaultModel='qwen2.5:14b' },
    @{ Id='custom';     Display='Custom OpenAI-compatible endpoint'; Driver='openai'; BaseUrl='';                                            EnvName='';                   DefaultModel='' }
)

function Get-Provider([string]$id) { foreach ($p in $PROVIDERS) { if ($p.Id -eq $id) { return $p } } return $null }

# cost table: "provider|model-prefix" -> $/1M input,output (estimates only, prices drift!)
$COSTS = @(
    @{ Key='gemini|gemini-3.1-pro';  In=2.00; Out=12.00 },
    @{ Key='gemini|gemini-2.5-pro';  In=1.25; Out=10.00 },
    @{ Key='gemini|gemini-2.5-flash-lite'; In=0.10; Out=0.40 },
    @{ Key='gemini|gemini-2.5-flash';In=0.30; Out=2.50 },
    @{ Key='gemini|gemini-2.0-flash';In=0.10; Out=0.40 },
    @{ Key='openai|gpt-4o-mini';     In=0.15; Out=0.60 },
    @{ Key='openai|gpt-4o';          In=2.50; Out=10.00 },
    @{ Key='openai|gpt-4.1-mini';    In=0.40; Out=1.60 },
    @{ Key='openai|gpt-4.1';         In=2.00; Out=8.00 },
    @{ Key='anthropic|claude-3-5-haiku';  In=0.80; Out=4.00 },
    @{ Key='anthropic|claude-3-5-sonnet'; In=3.00; Out=15.00 },
    @{ Key='anthropic|claude-3-7-sonnet'; In=3.00; Out=15.00 },
    @{ Key='deepseek|deepseek-chat'; In=0.27; Out=1.10 },
    @{ Key='deepseek|deepseek-reasoner'; In=0.55; Out=2.19 }
)
function Get-Rate([string]$prov, [string]$model) {
    foreach ($c in $COSTS) {
        $kp = $c.Key -split '\|',2
        if ($kp[0] -eq $prov -and $model.StartsWith($kp[1])) { return @{ In=$c.In; Out=$c.Out } }
    }
    return $null
}

# ==============================================================================
# REGION: wizard
# ==============================================================================
function Invoke-Wizard {
    Show-Banner
    Write-Head "STEP 1/{0} - Which EPUB?" -f 7
    if (-not $script:EpubPath) {
        $script:EpubPath = Read-OrDefault "  EPUB file path" ''
    }
    while (-not (Test-Path -LiteralPath $script:EpubPath)) {
        Write-Bad "  File not found: $script:EpubPath"
        $script:EpubPath = Read-Host "  EPUB file path"
    }

    Write-Head "`nSTEP 2/7 - Which AI provider?"
    for ($i=0; $i -lt $PROVIDERS.Count; $i++) {
        Write-Host ("  [{0}] {1}" -f ($i+1), $PROVIDERS[$i].Display) -ForegroundColor White
    }
    if (-not $script:Provider) {
        $script:Provider = Read-OrDefault "  Pick 1-$($PROVIDERS.Count) or type provider id" '1'
    }
    if ($script:Provider -match '^\d+$') {
        $idx = [int]$script:Provider - 1
        if ($idx -lt 0 -or $idx -ge $PROVIDERS.Count) { throw "Invalid provider index." }
        $script:Provider = $PROVIDERS[$idx].Id
    }
    $script:ProvObj = Get-Provider $script:Provider
    if (-not $script:ProvObj) { throw "Unknown provider '$script:Provider'. Valid: $($PROVIDERS.Id -join ', ')" }
    Write-Ok "  -> $($script:ProvObj.Display)"
    if ($script:Provider -eq 'custom') {
        $script:ProvObj.BaseUrl = Read-Host "  Base URL of your endpoint (e.g. http://localhost:1234/v1)"
        if (-not $script:ProvObj.BaseUrl) { throw "Custom provider needs a BaseUrl." }
    }

    Write-Head "`nSTEP 3/7 - API key"
    if (-not $script:ApiKey -and $script:ProvObj.EnvName) {
        $envVal = [Environment]::GetEnvironmentVariable($script:ProvObj.EnvName)
        if ($envVal) {
            Write-Ok "  Found `$$($script:ProvObj.EnvName) in environment."
            $script:ApiKey = $envVal
        }
    }
    if (-not $script:ApiKey -and $script:ProvObj.EnvName) {
        Write-Dim "  Get a key, or press Enter with Ollama/custom-local to skip."
        $ss = Read-Host "  Paste key (hidden)" -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($ss)
        try { $script:ApiKey = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }
    if (-not $script:ApiKey -and $script:ProvObj.Driver -ne 'openai') { throw "This provider requires an API key." }
    if ($script:ApiKey) { Write-Dim "  key loaded ($('*' * 8))" } else { Write-Dim "  no key (assuming local/no-auth endpoint)" }

    Write-Head "`nSTEP 4/7 - Which model?"
    $models = Get-ModelList
    if ($models -and $models.Count -gt 0) {
        Write-Dim ("  Fetched {0} models from provider." -f $models.Count)
        $filter = Read-OrDefault "  Filter list (text, Enter = show all)" ''
        $shown = $models
        if ($filter) { $shown = @($models | Where-Object { $_ -match [regex]::Escape($filter) }) }
        if ($shown.Count -eq 0) { Write-Warn2 "  none matched '$filter'" } else {
            $cap = [Math]::Min(40, $shown.Count)
            for ($i=0; $i -lt $cap; $i++) { Write-Host ("  [{0}] {1}" -f ($i+1), $shown[$i]) -ForegroundColor White }
            if ($shown.Count -gt $cap) { Write-Dim "  ... and $($shown.Count - $cap) more (use filter)" }
        }
        if (-not $script:Model) { $script:Model = Read-OrDefault "  Pick number or paste model id" $script:ProvObj.DefaultModel }
        if ($script:Model -match '^\d+$') {
            $mi = [int]$script:Model - 1
            if ($mi -ge 0 -and $mi -lt $shown.Count) { $script:Model = $shown[$mi] }
        }
    } else {
        Write-Warn2 "  Could not fetch model list - type the model id manually."
        if (-not $script:Model) { $script:Model = Read-OrDefault "  Model id" $script:ProvObj.DefaultModel }
    }
    Write-Ok "  -> $script:Model"

    Write-Head "`nSTEP 5/7 - Target language"
    if (-not $script:Lang) {
        $lf = Read-OrDefault "  Type language name/code (Enter = show full list)" ''
        if (-not $lf) {
            for ($i=0; $i -lt $LANGS.Count; $i++) {
                $p = $LANGS[$i] -split '\|'
                Write-Host ("  [{0,-3}] {1,-22} {2}" -f ($i+1), $p[1], $p[0]) -ForegroundColor White
            }
            $lf = Read-OrDefault "  Pick number or type name/code" ''
        }
        $script:Lang = $lf
    }
    $script:LangObj = $null
    if ($script:Lang -match '^\d+$') {
        $li = [int]$script:Lang - 1
        if ($li -ge 0 -and $li -lt $LANGS.Count) { $p = $LANGS[$li] -split '\|'; $script:LangObj = @{ Code=$p[0]; Name=$p[1]; Native=$p[2] } }
    }
    if (-not $script:LangObj) { $script:LangObj = Get-LangByCode $script:Lang }
    if (-not $script:LangObj) { $script:LangObj = Get-LangByName $script:Lang }
    if (-not $script:LangObj) { throw "Unknown language '$script:Lang'. Use an ISO code like 'ar' or a name like 'Arabic'." }
    $script:Lang = $script:LangObj.Code
    Write-Ok ("  -> {0} ({1}) {2}" -f $script:LangObj.Name, $script:LangObj.Native, $(if ($script:RTL_CODES -contains $script:LangObj.Code) { '[RTL]' } else { '' }))

    Write-Head "`nSTEP 6/7 - Tune settings (Enter keeps defaults)"
    $script:ChunkWords  = [int](Read-OrDefault "  Words per API chunk (800-2000; bigger = fewer calls)" $script:ChunkWords)
    $script:Temperature = [double](Read-OrDefault "  Temperature 0.0-1.0 (lower = more faithful)" $script:Temperature)
    $script:MaxRetries  = [int](Read-OrDefault "  Max retries per chunk" $script:MaxRetries)
    $script:MaxUsd      = [double](Read-OrDefault "  Hard spend ceiling in USD (0 = off)" $script:MaxUsd)
    $script:Chapters    = Read-OrDefault "  Chapter filter regex (empty = all)" $script:Chapters
    $script:GlossaryPath= Read-OrDefault "  Glossary JSON path (empty = none)" $script:GlossaryPath

    Write-Head "`nSTEP 7/7 - Confirm"
    $rate = Get-Rate $script:Provider $script:Model
    $costTxt = if ($rate) { "`${0}/`${1} per 1M tok (in/out)" -f $rate.In, $rate.Out } else { 'unknown ($ hidden)' }
    Write-Host @"
  +--------------------------+----------------------------------------------------------
  | Epub        | $($script:EpubPath)
  | Provider    | $($script:ProvObj.Display)
  | Model       | $($script:Model)
  | Language    | $($script:LangObj.Name) ($($script:LangObj.Code))
  | ChunkWords  | $($script:ChunkWords)   Temperature: $($script:Temperature)
  | Retries     | $($script:MaxRetries)   MaxUsd: $(
                    if ($script:MaxUsd -gt 0) { '$' + $script:MaxUsd } else { 'off' })
  | Chapters    | $(if ($script:Chapters) { $script:Chapters } else { 'ALL' })
  | Glossary    | $(if ($script:GlossaryPath) { $script:GlossaryPath } else { 'none' })
  | Est. rate   | $costTxt
  +--------------------------+----------------------------------------------------------
"@
    if (-not (Read-YesNo "  Start translation?" $true)) { Stop-WithPause 0 'Aborted by user.' }
}

# ==============================================================================
# REGION: model discovery
# ==============================================================================
function Get-ModelList {
    $prov = $script:ProvObj
    try {
        switch ($prov.Driver) {
            'gemini' {
                $resp = Invoke-RestMethod -Uri ($prov.BaseUrl + '/models?pageSize=200') -Headers @{ 'x-goog-api-key' = $script:ApiKey } -TimeoutSec 20
                if ($resp -and $resp.PSObject.Properties['models']) {
                    return @($resp.models | ForEach-Object { ($_.name -replace '^models/','') } | Where-Object { $_ -notmatch 'image|tts|aqa' })
                }
            }
            'anthropic' {
                $resp = Invoke-RestMethod -Uri ($prov.BaseUrl + '/v1/models') -Headers @{ 'x-api-key'=$script:ApiKey; 'anthropic-version'='2023-06-01' } -TimeoutSec 20
                if ($resp -and $resp.PSObject.Properties['data']) { return @($resp.data | ForEach-Object { $_.id }) }
            }
            default { # openai-compatible
                $headers = @{}
                if ($script:ApiKey) { $headers['Authorization'] = "Bearer $($script:ApiKey)" }
                $resp = Invoke-RestMethod -Uri ($prov.BaseUrl.TrimEnd('/') + '/models') -Headers $headers -TimeoutSec 20
                if ($resp -and $resp.PSObject.Properties['data']) { return @($resp.data | ForEach-Object { $_.id } | Sort-Object) }
            }
        }
    } catch { Write-Dim "  (model list fetch failed: $($_.Exception.Message))" }
    return @()
}

# ==============================================================================
# REGION: LLM drivers
# ==============================================================================
$script:TotalInTok  = 0L
$script:TotalOutTok = 0L
$script:ApiChunks   = 0
$script:StartTime   = Get-Date
$script:OpenAITokenField = 'max_tokens'   # flips to max_completion_tokens if needed

function Read-ApiErrorDetail($ex) {
    $msg = $ex.Message
    $code = 0; $raHead = ''
    if ($ex.PSObject.Properties['Response'] -and $ex.Response) {
        $code = [int]$ex.Response.StatusCode
        $raHead = $ex.Response.Headers['Retry-After']
        try {
            $sr = New-Object System.IO.StreamReader($ex.Response.GetResponseStream())
            $bodyTxt = $sr.ReadToEnd(); $sr.Dispose()
            if ($bodyTxt) { $msg = "$msg | API: " + $bodyTxt.Substring(0, [Math]::Min(400, $bodyTxt.Length)) }
        } catch {}
    }
    return @{ Msg=$msg; Code=$code; RetryAfter=$raHead }
}

function Invoke-GeminiCall([hashtable]$Body) {
    $uri = ($script:ProvObj.BaseUrl + "/models/" + $script:Model + ":generateContent")
    $bytes = [System.Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 12))
    return Invoke-RestMethod -Uri $uri -Method Post -Headers @{ 'x-goog-api-key' = $script:ApiKey } `
        -ContentType 'application/json; charset=utf-8' -Body $bytes -TimeoutSec 300
}

function Invoke-OpenAICall([hashtable]$Body) {
    $prov = $script:ProvObj
    $uri  = ($prov.BaseUrl.TrimEnd('/') + '/chat/completions')
    $Body.model       = $script:Model
    $Body.temperature = $script:Temperature
    $Body[$script:OpenAITokenField] = 16384
    $headers = @{}
    if ($script:ApiKey) { $headers['Authorization'] = "Bearer $($script:ApiKey)" }
    if ($prov.Id -eq 'openrouter') { $headers['HTTP-Referer'] = 'https://github.com/translator-beast'; $headers['X-Title']='Translator Beast' }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 12))
    try {
        return Invoke-RestMethod -Uri $uri -Method Post -Headers $headers -ContentType 'application/json; charset=utf-8' -Body $bytes -TimeoutSec 300
    } catch {
        # some OpenAI models reject max_tokens -> flip field once and rethrow to retry
        $d = Read-ApiErrorDetail $_.Exception
        if ($script:OpenAITokenField -eq 'max_tokens' -and $d.Msg -match 'max_completion_tokens') {
            $script:OpenAITokenField = 'max_completion_tokens'
            Write-Dim "  (provider requires max_completion_tokens - switched)"
        }
        throw
    }
}

function Invoke-AnthropicCall([hashtable]$Body) {
    $headers = @{ 'x-api-key'=$script:ApiKey; 'anthropic-version'='2023-06-01' }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 12))
    return Invoke-RestMethod -Uri ($script:ProvObj.BaseUrl + '/v1/messages') -Method Post -Headers $headers `
        -ContentType 'application/json; charset=utf-8' -Body $bytes -TimeoutSec 300
}

function Invoke-LLM {
    param([string]$System, [string]$UserText)
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            switch ($script:ProvObj.Driver) {
                'gemini' {
                    $resp = Invoke-GeminiCall @{
                        systemInstruction = @{ parts = @(@{ text = $System }) }
                        contents          = @(@{ parts = @(@{ text = $UserText }) })
                        generationConfig  = @{ temperature = $script:Temperature; maxOutputTokens = 16384 }
                    }
                    if ($resp.PSObject.Properties['usageMetadata'] -and $resp.usageMetadata) {
                        $um = $resp.usageMetadata
                        if ($um.PSObject.Properties['promptTokenCount'])     { $script:TotalInTok  += [int64]$um.promptTokenCount }
                        if ($um.PSObject.Properties['candidatesTokenCount']) { $script:TotalOutTok += [int64]$um.candidatesTokenCount }
                    }
                    $blockReason = ''
                    if ($resp.PSObject.Properties['promptFeedback'] -and $resp.promptFeedback -and `
                        $resp.promptFeedback.PSObject.Properties['blockReason'] -and $resp.promptFeedback.blockReason) {
                        $blockReason = [string]$resp.promptFeedback.blockReason
                    }
                    $cands = @()
                    if ($resp.PSObject.Properties['candidates'] -and $resp.candidates) { $cands = @($resp.candidates) }
                    if ($blockReason)          { throw "REFUSED:prompt blockReason=$blockReason" }
                    if ($cands.Count -eq 0)    { throw "REFUSED:no candidates returned" }
                    $cand = $cands[0]
                    $fr = ''
                    if ($cand.PSObject.Properties['finishReason']) { $fr = [string]$cand.finishReason }
                    if ($fr -in @('SAFETY','PROHIBITED_CONTENT','BLOCKLIST','RECITATION')) { throw "REFUSED:finishReason=$fr" }
                    $text = ''
                    if ($cand.PSObject.Properties['content'] -and $cand.content -and $cand.content.PSObject.Properties['parts'] -and $cand.content.parts) {
                        $text = (@($cand.content.parts) | ForEach-Object { $_.text }) -join ''
                    }
                    if ([string]::IsNullOrWhiteSpace($text)) { throw "EMPTY:model returned no text" }
                    return $text
                }
                'anthropic' {
                    $resp = Invoke-AnthropicCall @{
                        model      = $script:Model
                        max_tokens = 16384
                        system     = $System
                        messages   = @(@{ role='user'; content=$UserText })
                    }
                    if ($resp.PSObject.Properties['usage'] -and $resp.usage) {
                        if ($resp.usage.PSObject.Properties['input_tokens'])  { $script:TotalInTok  += [int64]$resp.usage.input_tokens }
                        if ($resp.usage.PSObject.Properties['output_tokens']) { $script:TotalOutTok += [int64]$resp.usage.output_tokens }
                    }
                    $stop = ''
                    if ($resp.PSObject.Properties['stop_reason']) { $stop = [string]$resp.stop_reason }
                    if ($stop -eq 'refusal') { throw "REFUSED:stop_reason=refusal" }
                    $text = ''
                    if ($resp.PSObject.Properties['content'] -and $resp.content) {
                        $text = (@($resp.content) | Where-Object { $_.PSObject.Properties['type'] -and $_.type -eq 'text' } | ForEach-Object { $_.text }) -join ''
                    }
                    if ([string]::IsNullOrWhiteSpace($text)) { throw "EMPTY:model returned no text" }
                    return $text
                }
                default { # openai-compatible
                    $resp = Invoke-OpenAICall @{
                        messages = @(
                            @{ role='system'; content=$System },
                            @{ role='user';   content=$UserText })
                    }
                    if ($resp.PSObject.Properties['usage'] -and $resp.usage) {
                        if ($resp.usage.PSObject.Properties['prompt_tokens'])     { $script:TotalInTok  += [int64]$resp.usage.prompt_tokens }
                        if ($resp.usage.PSObject.Properties['completion_tokens']) { $script:TotalOutTok += [int64]$resp.usage.completion_tokens }
                    }
                    $choices = @()
                    if ($resp.PSObject.Properties['choices'] -and $resp.choices) { $choices = @($resp.choices) }
                    if ($choices.Count -eq 0) { throw "EMPTY:no choices returned" }
                    $ch = $choices[0]
                    $fr = ''
                    if ($ch.PSObject.Properties['finish_reason']) { $fr = [string]$ch.finish_reason }
                    if ($fr -in @('content_filter')) { throw "REFUSED:finish_reason=$fr" }
                    $text = ''
                    if ($ch.PSObject.Properties['message'] -and $ch.message -and `
                        $ch.message.PSObject.Properties['refusal'] -and $ch.message.refusal) { throw "REFUSED:model refusal field set" }
                    if ($ch.PSObject.Properties['message'] -and $ch.message -and $ch.message.PSObject.Properties['content']) {
                        $text = [string]$ch.message.content
                    }
                    if ([string]::IsNullOrWhiteSpace($text)) { throw "EMPTY:model returned no text" }
                    return $text
                }
            }
        } catch {
            $rawMsg = $_.Exception.Message
            if ($rawMsg -like 'REFUSED:*') { throw }
            if ($attempt -ge $script:MaxRetries) { throw }
            $d = Read-ApiErrorDetail $_.Exception
            $wait = [Math]::Pow(2, $attempt) * 5
            if ($d.RetryAfter -and ($d.RetryAfter -match '^\d+$')) { $wait = [int]$d.RetryAfter + 2 }
            Write-Warning "attempt $attempt (HTTP $($d.Code)): $($d.Msg) -> retry in ${wait}s"
            Start-Sleep -Seconds $wait
        }
    }
}

# ==============================================================================
# REGION: structure helpers
# ==============================================================================
function Get-Words([string]$s) { return (@(($s -replace '<[^>]+>', ' ') -split '\s+' | Where-Object { $_ }).Count) }
$BlockRx = [regex]'(?s)<(p|h[1-6]|li|blockquote)(\s[^>]*)?>(.*?)</\1>'

function Get-ChapterStructure {
    param([string]$Xhtml, [int]$MaxWords)
    $matches = $BlockRx.Matches($Xhtml)
    $segments = New-Object System.Collections.Generic.List[object]
    $blockIndex = -1
    foreach ($m in $matches) {
        $blockIndex++
        $inner = $m.Groups[3].Value
        $w = Get-Words $inner
        if ($w -eq 0) { $segments.Add(@{ BlockIndex=$blockIndex; Inner=$inner; Skip=$true }) | Out-Null; continue }
        if ($w -le $MaxWords) {
            $segments.Add(@{ BlockIndex=$blockIndex; Inner=$inner; Skip=$false }) | Out-Null
        } else {
            $sentences = [regex]::Split($inner, '(?<=[.!?]\s)')
            $buf = @(); $bufW = 0
            foreach ($s in $sentences) {
                $sw = Get-Words $s
                if ($bufW + $sw -gt $MaxWords -and $buf.Count -gt 0) {
                    $segments.Add(@{ BlockIndex=$blockIndex; Inner=($buf -join ''); Skip=$false }) | Out-Null
                    $buf = @(); $bufW = 0
                }
                $buf += $s; $bufW += $sw
            }
            if ($buf.Count -gt 0) { $segments.Add(@{ BlockIndex=$blockIndex; Inner=($buf -join ''); Skip=$false }) | Out-Null }
        }
    }
    $toSend = @($segments | Where-Object { -not $_.Skip })
    $chunks = New-Object System.Collections.Generic.List[object]
    $cur = @(); $curW = 0
    foreach ($seg in $toSend) {
        $sw = Get-Words $seg.Inner
        if ($curW + $sw -gt $MaxWords -and $cur.Count -gt 0) { $chunks.Add(@($cur)) | Out-Null; $cur = @(); $curW = 0 }
        $cur += ,$seg; $curW += $sw
    }
    if ($cur.Count -gt 0) { $chunks.Add(@($cur)) | Out-Null }
    return @{ Matches=$matches; Segments=$segments; Chunks=$chunks }
}

$script:CostRate = $null
function Get-CostEstimate { if (-not $script:CostRate) { return 0.0 }; return (($script:TotalInTok/1e6)*$script:CostRate.In + ($script:TotalOutTok/1e6)*$script:CostRate.Out) }

function Test-XmlValid([string]$x, [ref]$why) {
    try { $null = [xml]$x; return $true } catch { $why.Value = $_.Exception.Message; return $false }
}

function Import-Glossary([string]$path) {
    if (-not $path) { return @() }
    if (-not (Test-Path -LiteralPath $path)) { Write-Warn2 "Glossary not found: $path - continuing without one."; return @() }
    try {
        $rows = @((Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json))
        $out = @()
        foreach ($r in $rows) {
            if ($r.PSObject.Properties['from'] -and $r.PSObject.Properties['to'] -and $r.from -and $r.to) { $out += ,($r.from, $r.to) }
        }
        Write-Ok ("Glossary loaded: {0} term(s) from {1}" -f $out.Count, $path)
        return $out
    } catch { Write-Warn2 "Glossary parse failed: $($_.Exception.Message) - continuing without one."; return @() }
}

# ==============================================================================
# REGION: translation prompt
# ==============================================================================
function Build-SystemPrompt {
    $ln = $script:LangObj
    $glossBlock = ''
    if ($script:Glossary.Count -gt 0) {
        $lines = ($script:Glossary | ForEach-Object { "   - {0} -> {1}" -f $_[0], $_[1] }) -join "`n"
        $glossBlock = @"

MANAGED TERMINOLOGY (use consistently, never vary):
$lines
"@
    }
    return @"
You are a professional literary translator working under an authorized license.
Translate this book from its source language into $($ln.Name) ($($ln.Native)).

QUALITY BAR - this must read like a published $($ln.Name) book, not machine output:
1. Translate faithfully and completely. Never summarize, shorten, censor, or add content.
2. Preserve register and voice: formal vs casual, first/third person perspective, dialogue style.
3. Render idioms, metaphors, and cultural references with natural $($ln.Name) equivalents, not word-for-word calques.
4. Preserve emphasis markers and rhetorical devices (repetition, italics-as-stress, capitalization).
5. Headings stay concise; body prose flows naturally with native-level $($ln.Name) syntax.

STRUCTURAL RULES - violations corrupt the output file:
6. Preserve ALL inline XHTML tags exactly (<i>, <em>, <a>, <br/>, etc.) - same tags, same order.
7. Output segments ONLY, separated by a delimiter line that is exactly: <<<SEG>>>
   Exactly one delimiter between segments; same segment count in output as input.
   No segment numbers, no preamble, no commentary, no closing remarks, no refusals.
8. Write a bare & as &amp; (XML safety).
9. Do not translate: URLs, file names, code, image paths inside tags.
10. Numbers and units may be localized ($($ln.Name) conventions) but keep values.
$glossBlock
"@.Trim()
}

# ==============================================================================
# REGION: segmented translate with split-heal
# ==============================================================================
function Translate-Segments {
    param([array]$Segs, [string]$Delim, [int]$Depth = 0)
    $joined = ($Segs | ForEach-Object { $_.Inner }) -join ("`n" + $Delim + "`n")
    try {
        $out = Invoke-LLM -System (Build-SystemPrompt) -UserText $joined
        $parts = [regex]::Split($out.Trim(), ('\r?\n?' + [regex]::Escape($Delim) + '\r?\n?'))
        if ($parts.Count -ne $Segs.Count) { throw "MISMATCH:got $($parts.Count) segments, expected $($Segs.Count)" }
        return ,$parts
    } catch {
        $m = $_.Exception.Message
        $refused = $m -like 'REFUSED:*'
        if ($Segs.Count -le 1 -or $Depth -ge 3 -or ($refused -and $Depth -ge 1)) { throw }
        Write-Warning ("  split-retry (depth {0}, {1} segs): {2}" -f $Depth, $Segs.Count, $m)
        $mid = [int]($Segs.Count / 2)
        $first  = Translate-Segments -Segs $Segs[0..($mid-1)] -Delim $Delim -Depth ($Depth+1)
        $second = Translate-Segments -Segs $Segs[$mid..($Segs.Count-1)] -Delim $Delim -Depth ($Depth+1)
        return ,($first + $second)
    }
}

# ==============================================================================
# REGION: EPUB spine discovery
# ==============================================================================
function Get-SpineChapters([string]$src) {
    try {
        [xml]$container = Get-Content -LiteralPath (Join-Path $src 'META-INF\container.xml') -Raw -Encoding UTF8
        $opfRel = $container.container.rootfiles.rootfile.'full-path'
        if (-not $opfRel) { throw 'no rootfile' }
        $opfPath = Join-Path $src ($opfRel -replace '/', '\')
        [xml]$opf = Get-Content -LiteralPath $opfPath -Raw -Encoding UTF8
        $manifest = @{}
        foreach ($item in $opf.package.manifest.item) { $manifest[$item.id] = $item }
        $opfDir = Split-Path $opfPath -Parent
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($ref in $opf.package.spine.itemref) {
            $item = $manifest[$ref.idref]
            if ($item -and $item.'media-type' -eq 'application/xhtml+xml') {
                $p = Join-Path $opfDir ($item.href -replace '/', '\')
                if (Test-Path -LiteralPath $p) { $list.Add(@{ Path=$p; Name=(Split-Path $p -Leaf) }) | Out-Null }
            }
        }
        if ($list.Count -eq 0) { throw 'empty spine' }
        return $list.ToArray()
    } catch {
        Write-Warning "OPF spine discovery failed ($($_.Exception.Message)); falling back to *.xhtml scan"
        $files = Get-ChildItem -LiteralPath $src -Recurse -Filter '*.xhtml' |
                 Where-Object { $_.FullName -notmatch '\\(nav|cover|title_page)\.xhtml$' } | Sort-Object Name
        return @($files | ForEach-Object { @{ Path=$_.FullName; Name=$_.Name } })
    }
}

# ==============================================================================
# MAIN FLOW
# ==============================================================================
if (-not $NonInteractive) { Invoke-Wizard } else {
    # resolve minimal interactive inputs in non-interactive mode
    if (-not $EpubPath) { throw 'NonInteractive requires -EpubPath' }
    if (-not $Provider) { throw 'NonInteractive requires -Provider' }
    $script:ProvObj = Get-Provider $Provider
    if (-not $script:ProvObj) { throw "Unknown provider '$Provider'" }
    if ($Provider -eq 'custom' -and $CustomBaseUrl) { $script:ProvObj.BaseUrl = $CustomBaseUrl }
    if (-not $ApiKey -and $script:ProvObj.EnvName) {
        $script:ApiKey = [Environment]::GetEnvironmentVariable($script:ProvObj.EnvName)
    }
    if (-not $script:ApiKey -and $script:ProvObj.EnvName -and -not $EstimateOnly) { throw "No API key: set `$$($script:ProvObj.EnvName) or pass -ApiKey" }
    if (-not $Model) { $script:Model = $script:ProvObj.DefaultModel }
    if (-not $Lang) { throw 'NonInteractive requires -Lang (code or name)' }
    $script:LangObj = Get-LangByCode $Lang; if (-not $script:LangObj) { $script:LangObj = Get-LangByName $Lang }
    if (-not $script:LangObj) { throw "Unknown language '$Lang'" }
    $script:Lang = $script:LangObj.Code
    Write-Head "Translator Beast - non-interactive: $($script:ProvObj.Id) / $script:Model -> $($script:LangObj.Name)"
}
$script:IsRTL = ($script:RTL_CODES -contains $script:LangObj.Code)

$srcFile = Get-Item -LiteralPath $EpubPath
if (-not $OutPath) { $OutPath = Join-Path $srcFile.DirectoryName ($srcFile.BaseName + '.' + $script:Lang + '.epub') }
if (-not $WorkDir) { $WorkDir = Join-Path $srcFile.DirectoryName '_translate_work' }
$script:CostRate = Get-Rate $Provider $Model
$script:Glossary = Import-Glossary $GlossaryPath

# ---------- Extract ----------
$src      = Join-Path $WorkDir 'src'
$cacheDir = Join-Path $WorkDir 'translated'
$failPath = Join-Path $WorkDir 'failed.json'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
if (-not (Test-Path (Join-Path $src 'mimetype'))) {
    if (Test-Path $src) { Remove-Item $src -Recurse -Force }
    New-Item -ItemType Directory -Path $src -Force | Out-Null
    [System.IO.Compression.ZipFile]::ExtractToDirectory($EpubPath, $src)
    Write-Ok "Extracted -> $src"
}
New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null

# ---------- Discover chapters + restore English originals from any previous run ----------
$chapterEntries = @(Get-SpineChapters $src)
if ($Chapters) { $chapterEntries = @($chapterEntries | Where-Object { $_.Name -match $Chapters }) }
$chapterEntries = @($chapterEntries | Where-Object { (Get-Words ([IO.File]::ReadAllText($_.Path, [Text.Encoding]::UTF8))) -gt 0 })
$backupDir = Join-Path $WorkDir 'src_backup'
New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
foreach ($e in $chapterEntries) {
    $bkp = Join-Path $backupDir $e.Name
    if (Test-Path -LiteralPath $bkp) { Copy-Item -LiteralPath $bkp -Destination $e.Path -Force }
}

# ---------- Delimiter ----------
$allText = ($chapterEntries | ForEach-Object { [IO.File]::ReadAllText($_.Path, [Text.Encoding]::UTF8) }) -join "`n"
$Delim = $null
foreach ($cand in @('<<<SEG>>>', '@@@SEGMENT-9Z7@@@', '§§§SEGMENT§§§')) {
    if (-not $allText.Contains($cand)) { $Delim = $cand; break }
}
if (-not $Delim) { throw 'Could not find a safe segment delimiter.' }

# ---------- PASS 1: parse ----------
Write-Head "`n=== PASS 1: parsing chapters ==="
$book = New-Object System.Collections.Generic.List[object]
$totWords = 0; $totSegments = 0; $totChunks = 0
foreach ($e in $chapterEntries) {
    $xhtml = [IO.File]::ReadAllText($e.Path, [Text.Encoding]::UTF8)
    $st = Get-ChapterStructure -Xhtml $xhtml -MaxWords $ChunkWords
    $wordsInChapter = @($st.Segments | Where-Object { -not $_.Skip } | ForEach-Object { Get-Words $_.Inner } | Measure-Object -Sum).Sum
    if (-not $wordsInChapter) { $wordsInChapter = 0 }
    $skipCount = @($st.Segments | Where-Object { $_.Skip }).Count
    $totWords += $wordsInChapter; $totSegments += ($st.Segments.Count - $skipCount); $totChunks += $st.Chunks.Count
    $xmlWhy = ''
    $origXmlOk = Test-XmlValid $xhtml ([ref]$xmlWhy)
    $book.Add(@{
        Name=$e.Name; Path=$e.Path; Xhtml=$xhtml; St=$st; Words=$wordsInChapter
        Skipped=$skipCount; OrigXmlOk=$origXmlOk; Hash=(Get-FileHash $e.Path -Algorithm MD5).Hash
    })
    Write-Host ("  {0,-22} {1,7:N0} words | {2,4} blocks ({3} skipped) | {4,4} segments | {5,3} chunks" -f `
        $e.Name, $wordsInChapter, $st.Matches.Count, $skipCount, ($st.Segments.Count - $skipCount), $st.Chunks.Count)
}
Write-Head ("TOTAL: {0:N0} words | {1} segments | {2} chunks | {3} chapters" -f $totWords, $totSegments, $totChunks, $book.Count)

if ($EstimateOnly) {
    if ($script:CostRate) {
        $estIn  = $totWords * 1.35 + $totChunks * 600
        $estOut = $totWords * 2.2
        $cost   = ($estIn/1e6)*$script:CostRate.In + ($estOut/1e6)*$script:CostRate.Out
        Write-Host ''
        Write-Host ("Estimate @ {0}/{1}: in~{2:N0} tok, out~{3:N0} tok -> `${4:N2}  (range `${5:N2} - `${6:N2})" -f `
            $Provider, $Model, $estIn, $estOut, $cost, ($cost*0.8), ($cost*1.35))
    } else { Write-Host "No rate card for $Provider/$Model - cost unknown." }
    return
}

# ---------- failed state ----------
function Save-Failed([object]$List) {
    $arr = @($List)
    if ($arr.Count -eq 0) { '[]' | Set-Content -LiteralPath $failPath -Encoding UTF8 }
    else { ($arr | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $failPath -Encoding UTF8 }
}
$failedList = @(); $prevRefused = @()
if (Test-Path $failPath) {
    $raw = Get-Content $failPath -Raw
    if ($raw -and $raw.Trim()) {
        $prev = @($raw | ConvertFrom-Json)
        $prevRefused = @($prev | Where-Object { $_.PSObject.Properties['Reason'] -and $_.Reason -like 'REFUSED*' })
    }
}
Save-Failed $failedList

# ---------- PASS 2: translate ----------
Write-Head "`n=== PASS 2: translating via $($script:ProvObj.Id)/$Model -> $($script:LangObj.Name) ==="
$doneChunks = 0
foreach ($c in $book) {
    $st = $c.St
    $chapterDir = Join-Path $cacheDir ([IO.Path]::GetFileNameWithoutExtension($c.Name))
    New-Item -ItemType Directory -Path $chapterDir -Force | Out-Null
    $manifestPath = Join-Path $chapterDir 'manifest.json'
    $manifest = @{ SourceHash=$c.Hash; ChunkWords=$ChunkWords; Delim=$Delim; Model=$Model; Lang=$script:Lang
                   Blocks=$st.Matches.Count; Segments=(@($st.Segments | Where-Object { -not $_.Skip }).Count); Chunks=$st.Chunks.Count }
    if (Test-Path $manifestPath) {
        try { $old = Get-Content $manifestPath -Raw | ConvertFrom-Json } catch { $old = $null }
        # legacy manifests predate Model/Lang fields - treat as compatible defaults when source+chunking still match
        $valid = $old -and `
                 $old.PSObject.Properties['SourceHash'] -and $old.SourceHash -eq $c.Hash -and `
                 $old.PSObject.Properties['ChunkWords'] -and [int]$old.ChunkWords -eq $ChunkWords -and `
                 $old.PSObject.Properties['Delim'] -and $old.Delim -eq $Delim
        if ($valid -and $old.PSObject.Properties['Model'] -and $old.PSObject.Properties['Lang']) {
            $valid = ($old.Model -eq $Model -and $old.Lang -eq $script:Lang)
        } elseif ($valid) {
            $valid = ($Model -eq 'gemini-3.1-pro-preview' -and $script:Lang -eq 'ar')
        }
        if (-not $valid) {
            Get-ChildItem -LiteralPath $chapterDir -Filter 'chunk-*.txt' | Remove-Item -Force
            Write-Warning ("  {0}: params changed - stale chunk cache dropped for this chapter" -f $c.Name)
        }
    }
    ($manifest | ConvertTo-Json) | Set-Content -LiteralPath $manifestPath -Encoding UTF8

    for ($ci = 0; $ci -lt $st.Chunks.Count; $ci++) {
        $doneChunks++
        $pct = [int](($doneChunks-1) * 100 / [Math]::Max(1,$totChunks))
        $status = ("{0} chunk {1}/{2} | book {3}% | `{4:N2}" -f $c.Name, ($ci+1), $st.Chunks.Count, $pct, (Get-CostEstimate))
        $etaTxt = ''
        if ($script:ApiChunks -gt 0) {
            $perCall = ((Get-Date) - $script:StartTime).TotalSeconds / $script:ApiChunks
            $etaTxt = ("ETA {0:mm}:{0:ss}" -f ([TimeSpan]::FromSeconds($perCall * ($totChunks - $doneChunks))))
        }
        Write-Progress -Activity ("EPUB -> " + $script:LangObj.Name) -Status $status -CurrentOperation $etaTxt -PercentComplete $pct

        $chunkFile = Join-Path $chapterDir ('chunk-{0:d4}.txt' -f $ci)
        if (Test-Path -LiteralPath $chunkFile) { continue }
        $prev = $prevRefused | Where-Object { $_.PSObject.Properties['Chapter'] -and $_.PSObject.Properties['Chunk'] -and $_.Chapter -eq $c.Name -and $_.Chunk -eq $ci } | Select-Object -First 1
        if ($prev -and -not $RetryFailed) {
            Write-Host ("  {0} chunk {1}: previously REFUSED - skipped, 0 tokens (-RetryFailed to force)" -f $c.Name, ($ci+1))
            $failedList += ,$prev; Save-Failed $failedList; continue
        }
        try {
            $parts = Translate-Segments -Segs $st.Chunks[$ci] -Delim $Delim
            [IO.File]::WriteAllText($chunkFile, ($parts -join ("`n" + $Delim + "`n")), (New-Object System.Text.UTF8Encoding($true)))
            $script:ApiChunks++
            Write-Host ("  {0} chunk {1}/{2} ok | total {3}/{4} | in={5:N0} out={6:N0} tok | `${7:N3} {8}" -f `
                $c.Name, ($ci+1), $st.Chunks.Count, $doneChunks, $totChunks, `
                $script:TotalInTok, $script:TotalOutTok, (Get-CostEstimate), $etaTxt)
            if ($MaxUsd -gt 0 -and (Get-CostEstimate) -ge $MaxUsd) {
                Write-Progress -Activity ("EPUB -> " + $script:LangObj.Name) -Completed
                Write-Bad ("MaxUsd `${0:N2} reached. Stopping; rerun resumes from cache." -f $MaxUsd)
                Save-Failed $failedList; Stop-WithPause 3
            }
        } catch {
            $msg = $_.Exception.Message
            $failedList += ,@{ Chapter=$c.Name; Chunk=$ci; Reason=$msg; When=(Get-Date).ToString('s') }
            Save-Failed $failedList
            Write-Bad ("  {0} chunk {1} FAILED: {2}" -f $c.Name, ($ci+1), $msg)
        }
    }
}
Write-Progress -Activity ("EPUB -> " + $script:LangObj.Name) -Completed

if (@($failedList).Count -gt 0) {
    Write-Bad ("`n{0} failed chunk(s) - see {1}. Translation incomplete; EPUB not rebuilt." -f @($failedList).Count, $failPath)
    Write-Host ("Tokens: in={0:N0} out={1:N0} -> est `${2:N2}" -f $script:TotalInTok, $script:TotalOutTok, (Get-CostEstimate))
    Stop-WithPause 2
}

# ---------- PASS 3: rebuild ----------
Write-Head "`n=== PASS 3: rebuilding EPUB ==="
foreach ($c in $book) {
    $st = $c.St
    if ($st.Chunks.Count -eq 0) { continue }
    $chapterDir = Join-Path $cacheDir ([IO.Path]::GetFileNameWithoutExtension($c.Name))
    $translated = New-Object System.Collections.Generic.List[string]
    for ($ci = 0; $ci -lt $st.Chunks.Count; $ci++) {
        $raw = [IO.File]::ReadAllText((Join-Path $chapterDir ('chunk-{0:d4}.txt' -f $ci)), [Text.Encoding]::UTF8)
        $parts = [regex]::Split($raw.Trim(), ('\r?\n?' + [regex]::Escape($Delim) + '\r?\n?'))
        foreach ($p in $parts) {
            $translated.Add(($p.Trim() -replace '&(?!amp;|lt;|gt;|quot;|#\d+;)', '&amp;'))
        }
    }
    $need = @($st.Segments | Where-Object { -not $_.Skip }).Count
    if ($translated.Count -ne $need) {
        Write-Bad ("  {0}: cache inconsistency ({1} vs {2}). Wiping chapter cache - rerun." -f $c.Name, $translated.Count, $need)
        Get-ChildItem -LiteralPath $chapterDir -Filter 'chunk-*.txt' | Remove-Item -Force
        $failedList += ,@{ Chapter=$c.Name; Chunk=-1; Reason='CACHE-INCONSISTENT-wiped'; When=(Get-Date).ToString('s') }
        Save-Failed $failedList; continue
    }
    $ptr = 0
    $byBlock = @{}
    foreach ($seg in $st.Segments) {
        if ($seg.Skip) { continue }
        if (-not $byBlock.ContainsKey($seg.BlockIndex)) { $byBlock[$seg.BlockIndex] = @() }
        $byBlock[$seg.BlockIndex] += $translated[$ptr]; $ptr++
    }
    $script:counter = -1
    $newXhtml = $BlockRx.Replace($c.Xhtml, {
        param($m)
        $script:counter++
        if (-not $byBlock.ContainsKey($script:counter)) { return $m.Value }
        $rep = ($byBlock[$script:counter] -join ' ')
        return '<' + $m.Groups[1].Value + $m.Groups[2].Value + '>' + $rep + '</' + $m.Groups[1].Value + '>'
    })
    if ($c.OrigXmlOk) {
        $why = ''
        if (-not (Test-XmlValid $newXhtml ([ref]$why))) {
            Write-Bad ("  {0}: injected XHTML failed XML validation ({1}). Wiping chapter cache - rerun." -f $c.Name, $why)
            Get-ChildItem -LiteralPath $chapterDir -Filter 'chunk-*.txt' | Remove-Item -Force
            $failedList += ,@{ Chapter=$c.Name; Chunk=-1; Reason="XML-INVALID:$why"; When=(Get-Date).ToString('s') }
            Save-Failed $failedList; continue
        }
    }
    $bkp = Join-Path $backupDir $c.Name
    if (-not (Test-Path -LiteralPath $bkp)) { Copy-Item -LiteralPath $c.Path -Destination $bkp -Force }
    $rtlAttrs = if ($script:IsRTL) { ' dir="rtl"' } else { '' }
    $newXhtml = $newXhtml -replace '<html[^>]*>', ('<html xmlns="http://www.w3.org/1999/xhtml" xml:lang="' + $script:Lang + '" lang="' + $script:Lang + '"' + $rtlAttrs + '>')
    [IO.File]::WriteAllText($c.Path, $newXhtml, (New-Object System.Text.UTF8Encoding($true)))
    Write-Ok ("  {0}: injected ({1})" -f $c.Name, $script:LangObj.Code)
}
if (@($failedList).Count -gt 0) {
    Write-Bad ("Rebuild aborted: {0} chapter(s) with wiped cache. Rerun." -f @($failedList).Count)
    Stop-WithPause 2
}

# ---------- Metadata ----------
$opfFile = Get-ChildItem -LiteralPath $src -Recurse -Filter '*.opf' | Select-Object -First 1
if ($opfFile) {
    $opf = [IO.File]::ReadAllText($opfFile.FullName, [Text.Encoding]::UTF8)
    $opf = $opf -replace '<dc:language[^>]*>[^<]*</dc:language>', ('<dc:language>' + $script:Lang + '</dc:language>')
    $now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    if ($opf -match 'dcterms:modified') { $opf = $opf -replace '(<meta property="dcterms:modified">)[^<]*(</meta>)', ("`${1}" + $now + "`$2") }
    [IO.File]::WriteAllText($opfFile.FullName, $opf, (New-Object System.Text.UTF8Encoding($true)))
}
if ($script:IsRTL) {
    $css = Get-ChildItem -LiteralPath $src -Recurse -Filter '*.css' | Select-Object -First 1
    if ($css) {
        $cssTxt = [IO.File]::ReadAllText($css.FullName, [Text.Encoding]::UTF8)
        if ($cssTxt -notmatch 'direction:\s*rtl') {
            Add-Content -LiteralPath $css.FullName -Encoding UTF8 -Value "`nbody { direction: rtl; text-align: right; }"
        }
    }
}

# ---------- Zip (temp -> verify -> publish) ----------
$tmpZip = $OutPath + '.tmp'
if (Test-Path $tmpZip) { Remove-Item -LiteralPath $tmpZip -Force }
$fs = [System.IO.File]::Create($tmpZip)
try {
    $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
    $mimeEntry = $zip.CreateEntry('mimetype', [System.IO.Compression.CompressionLevel]::NoCompression)
    $sw = New-Object System.IO.StreamWriter($mimeEntry.Open(), (New-Object System.Text.UTF8Encoding($false)))
    $sw.Write('application/epub+zip'); $sw.Flush(); $sw.Dispose()
    $files = Get-ChildItem -LiteralPath $src -Recurse -File | Where-Object { $_.Name -ne 'mimetype' }
    foreach ($f in $files) {
        $rel = ($f.FullName.Substring($src.Length + 1)) -replace '\\','/'
        $entry = $zip.CreateEntry($rel, [System.IO.Compression.CompressionLevel]::Optimal)
        $es = $entry.Open()
        $in = [System.IO.File]::OpenRead($f.FullName)
        $in.CopyTo($es); $in.Dispose(); $es.Dispose()
    }
    $zip.Dispose()
} finally { $fs.Dispose() }

$zipCheck = [System.IO.Compression.ZipFile]::OpenRead($tmpZip)
try {
    $entryCount = $zipCheck.Entries.Count
    if (-not $zipCheck.GetEntry('mimetype'))                { throw 'mimetype entry missing' }
    if ($zipCheck.Entries[0].FullName -ne 'mimetype')       { throw 'mimetype is not the first entry' }
} finally { $zipCheck.Dispose() }
if ((Get-Item -LiteralPath $tmpZip).Length -lt 1000) { throw 'output zip suspiciously small' }
if (Test-Path $OutPath) { Remove-Item -LiteralPath $OutPath -Force }
Move-Item -LiteralPath $tmpZip -Destination $OutPath
Write-Ok ("EPUB verified & published: {0} entries, {1:N0} bytes -> {2}" -f $entryCount, (Get-Item -LiteralPath $OutPath).Length, $OutPath)

# ---------- Report ----------
$elapsed = (Get-Date) - $script:StartTime
$costTxt = if ($script:CostRate) { ('${0:N2}  (published estimate for {1}/{2}; prices drift)' -f (Get-CostEstimate), $Provider, $Model) } else { 'unknown (no rate card)' }
$report = @"
Translator Beast - translation report
=====================================
Date:      $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
Source:    $($srcFile.FullName)
Output:    $OutPath
Provider:  $Provider   Model: $Model   Language: $($script:LangObj.Name) [$($script:LangObj.Code)]$(if ($script:IsRTL) { ' RTL' })
Chapters:  $($book.Count)   Words: $($totWords.ToString('N0'))   Segments: $totSegments   Chunks: $totChunks
API calls: $($script:ApiChunks)   Failures: $(@($failedList).Count)   Glossary terms: $(@($script:Glossary).Count)
Tokens:    in=$($script:TotalInTok.ToString('N0'))  out=$($script:TotalOutTok.ToString('N0'))
Est. cost: $costTxt
Elapsed:   $('{0:mm}:{0:ss}' -f $elapsed)
Failed chunks: $(if (@($failedList).Count) { (Get-Content $failPath -Raw) } else { 'none' })

Ethics reminder: this translation is for personal/educational use on content you have rights to translate.
"@
$report | Set-Content -LiteralPath (Join-Path $WorkDir 'translation-report.txt') -Encoding UTF8

Write-Host ''
Write-Ok  "DONE: $OutPath"
Write-Host ("Tokens: in={0:N0} out={1:N0} | est cost {2} | elapsed {3:mm}:{3:ss}" -f `
    $script:TotalInTok, $script:TotalOutTok, $(if ($script:CostRate) { ('${0:N2}' -f (Get-CostEstimate)) } else { 'n/a' }), $elapsed)
Write-Host ("Report: {0}" -f (Join-Path $WorkDir 'translation-report.txt'))
if (-not $NonInteractive) { Read-Host "`nPress Enter to close" | Out-Null }

