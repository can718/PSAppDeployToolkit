$ErrorActionPreference = 'Stop'

function Get-GitHubItems {
    param([string]$Uri, [string]$Collection, [string]$Token)

    $headers = @{
        Authorization = "Bearer $Token"
        Accept = 'application/vnd.github+json'
        'X-GitHub-Api-Version' = '2022-11-28'
    }
    for ($page = 1; ; $page++) {
        $response = Invoke-RestMethod -Uri "$Uri&per_page=100&page=$page" -Headers $headers
        $items = @($response.$Collection | Where-Object { $null -ne $_ })
        $items
        if ($items.Count -lt 100) { break }
    }
}

$upstream = 'PSAppDeployToolkit/PSAppDeployToolkit'
$upstreamApi = "https://api.github.com/repos/$upstream"
$runsUri = "$upstreamApi/actions/workflows/module-build.yml/runs?branch=main&event=push&status=success"
$selection = Get-GitHubItems -Uri $runsUri -Collection workflow_runs -Token $env:UPSTREAM_TOKEN | ForEach-Object {
    $run = $_
    $artifactsUri = "$upstreamApi/actions/runs/$($run.id)/artifacts?"
    $templates = @(Get-GitHubItems -Uri $artifactsUri -Collection artifacts -Token $env:UPSTREAM_TOKEN | Where-Object {
        !$_.expired -and ([DateTimeOffset]$_.expires_at -gt [DateTimeOffset]::UtcNow) -and
        $_.name -match '^PSAppDeployToolkit_Template_v[34]__main_\d{4}-\d{2}-\d{2}T\d{6}Z_[0-9a-f]{7,40}\.7z$'
    } | Group-Object { $_.name -replace '^PSAppDeployToolkit_Template_v[34]__', '' } | Where-Object {
        $_.Count -eq 2 -and $_.Group.name -match '^PSAppDeployToolkit_Template_v3__' -and
        $_.Group.name -match '^PSAppDeployToolkit_Template_v4__'
    })
    if ($templates.Count -gt 1) { throw "Multiple V3/V4 template pairs found in upstream run $($run.id)." }
    if ($templates.Count -eq 1) {
        $pair = @($templates[0].Group | Sort-Object name | Select-Object id, name, created_at, expires_at, digest)
        if (@($pair | Where-Object { $_.digest -notmatch '^sha256:[0-9a-f]{64}$' }).Count -ne 0) {
            throw "Missing or invalid SHA-256 digest for upstream run $($run.id)."
        }
        [ordered]@{
            repository = $upstream
            run_id = [string]$run.id
            run_url = $run.html_url
            run_created_at = $run.created_at
            head_sha = $run.head_sha
            artifacts = $pair
        }
    }
} | Select-Object -First 1

if (!$selection) { throw 'No successful upstream main build has a matching pair of unexpired V3/V4 templates.' }

$digestBytes = [Text.Encoding]::UTF8.GetBytes(($selection.artifacts.digest -join "`n"))
$pairKey = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($digestBytes)).ToLowerInvariant()
$marker = "upstream-templates-passed-$pairKey"
$shouldTest = $true
if ($env:RETEST_PASSED_UPSTREAM_TEMPLATES -ne '1') {
    $historyUri = "$env:GITHUB_API_URL/repos/$env:GITHUB_REPOSITORY/actions/artifacts?name=$marker"
    $passed = Get-GitHubItems -Uri $historyUri -Collection artifacts -Token $env:WORKFLOW_TOKEN | Where-Object {
        $_.name -eq $marker -and !$_.expired -and ([DateTimeOffset]$_.expires_at -gt [DateTimeOffset]::UtcNow)
    } | Select-Object -First 1
    $shouldTest = !$passed
}

$json = $selection | ConvertTo-Json -Depth 5 -Compress
$json | Set-Content -LiteralPath upstream-templates.json -Encoding utf8
@(
    "metadata=$json"
    "marker=$marker"
    "should-test=$($shouldTest.ToString().ToLowerInvariant())"
) | Add-Content -LiteralPath $env:GITHUB_OUTPUT -Encoding utf8

$details = @(
    '### Upstream deployment templates'
    "Run: $($selection.run_url) | Created: $($selection.run_created_at) | Commit: $($selection.head_sha)"
    foreach ($template in $selection.artifacts) {
        "- $($template.name) | Created: $($template.created_at) | Expires: $($template.expires_at) | Digest: $($template.digest)"
    }
    if (!$shouldTest) { 'Skipped: this template pair already passed both MCM and Intune.' }
)
$details | Write-Output
$details | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8