<#
    Pulls per-conversation message/action counts for the published
    agent from Application Insights over a measurement window,
    computes a cost-per-conversation signal (see lib/KbMonitoring.psm1),
    compares it against a rolling local history of past periods, and
    alerts — a GitHub Actions ::error:: annotation, a non-zero exit
    code, and an optional webhook (Send-KbCostAlert) — when the
    CURRENT period's per-conversation cost has jumped beyond
    -ThresholdPercent over its trailing baseline.

    WHY PER-CONVERSATION, NOT JUST TOTAL SPEND: total spend = (cost
    per conversation) x (conversation count). A feature-configuration
    change that silently adds an extra grounding call, an extra Action
    invocation, or a retry per turn multiplies cost per conversation —
    but if conversation volume happens to dip in the same window (a
    slow week, a seasonal lull, an unrelated usage drop), total spend
    can look flat or even down, hiding exactly the regression this
    script exists to catch. A total-spend dashboard would only ever
    catch this by accident, after the fact, and averaged across
    however many conversations diluted it. See docs/requirements/
    cost-anomaly-monitoring-design-note.md.

    NOT A REPLACEMENT for reconciling against the real Copilot Credits
    consumption figure in Power Platform Admin Center -> Resources ->
    Capacity -> Copilot Studio — this script has no confirmed API to
    pull that number (same gap CLAUDE.md rule 10 already flags for the
    cost model this reuses). "Estimated credits" here is a relative
    trend signal for anomaly detection, not an audited spend figure.

    UNVERIFIED against a real tenant: the Application Insights event
    names / custom-dimension property names this queries for — see
    Get-KbDefaultConversationCostQuery's own docstring before trusting
    the default KQL. Application Insights must already be enabled for
    the agent in the maker portal (Settings > Analytics) — this repo
    does not provision that toggle, same posture as the Direct Line
    channel evaluation/scripts/run-eval.ps1 depends on.
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
    [int]$WindowHours = 24,
    [datetime]$WindowEnd = (Get-Date),
    [double]$ThresholdPercent = 50.0,
    [int]$MinBaselinePeriods = 3,
    [int]$MaxBaselineHistoryPoints = 30,
    [double]$BlendedCreditsPerMessage = 3.2,
    [string]$HistoryPath = (Join-Path $PSScriptRoot '..' 'reports' 'cost-history.json'),
    [string]$OutputRoot = (Join-Path $PSScriptRoot '..' 'reports'),
    # NOTE: unlike -DryRun elsewhere in this repo (which computes a
    # real diff against live tenant state before a write), this script
    # never writes to the tenant at all -- -DryRun here just prints the
    # KQL it would run and skips the live query/secret read entirely.
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../../provisioning/modules/KbProvisioning.psm1" -Force
Import-Module "$PSScriptRoot/lib/KbMonitoring.psm1" -Force
Import-KbDotEnv

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
if (-not $overlay.monitoring -or -not $overlay.monitoring.app_insights_app_id -or -not $overlay.monitoring.app_insights_api_key_secret_name) {
    throw "provisioning/environments/$Environment.yaml has no monitoring.app_insights_app_id / monitoring.app_insights_api_key_secret_name set -- see that file's monitoring: block. Application Insights must be enabled for the agent first (Settings > Analytics in the maker portal), which this repo does not provision."
}

$windowStart = $WindowEnd.AddHours(-$WindowHours)
$query = Get-KbDefaultConversationCostQuery -Start $windowStart -End $WindowEnd

if ($DryRun) {
    Write-Host "Would query Application Insights app '$($overlay.monitoring.app_insights_app_id)' for window $windowStart -> $WindowEnd with:"
    Write-Host $query
    Write-Host "Dry-run complete. No live query made, no secret read, no history read or written."
    return
}

$apiKey = Get-KbSecret -SecretName $overlay.monitoring.app_insights_api_key_secret_name
$rawResult = Invoke-KbAppInsightsQuery -AppId $overlay.monitoring.app_insights_app_id -ApiKey $apiKey -Query $query
$rows = ConvertFrom-KbAppInsightsTable -QueryResult $rawResult

$metrics = Get-KbConversationCostMetrics -ConversationRows $rows -BlendedCreditsPerMessage $BlendedCreditsPerMessage

# --- rolling baseline history: local file, gitignored (see
# monitoring/README.md) -- in CI this is persisted across scheduled
# runs via actions/cache, see .github/workflows/monitor-cost.yml ---
$history = @()
if (Test-Path $HistoryPath) {
    $history = @(Get-Content $HistoryPath -Raw | ConvertFrom-Json)
}
$baselineValues = @(
    $history | Where-Object { $null -ne $_.MeanEstimatedCreditsPerConversation } |
        ForEach-Object { [double]$_.MeanEstimatedCreditsPerConversation }
)

$anomaly = Get-KbCostAnomaly -CurrentMetrics $metrics -BaselineHistory $baselineValues -ThresholdPercent $ThresholdPercent -MinBaselinePeriods $MinBaselinePeriods

$reportTimestamp = Get-Date -Format 'yyyy-MM-dd-HHmmss'
$reportDir = Join-Path $OutputRoot $reportTimestamp
New-Item -ItemType Directory -Path $reportDir -Force | Out-Null

$record = [PSCustomObject]@{
    Environment                         = $Environment
    WindowStart                         = $windowStart.ToString('o')
    WindowEnd                           = $WindowEnd.ToString('o')
    RanAt                               = (Get-Date).ToString('o')
    ConversationCount                   = $metrics.ConversationCount
    MeanMessagesPerConversation         = $metrics.MeanMessagesPerConversation
    MeanActionsPerConversation          = $metrics.MeanActionsPerConversation
    MeanEstimatedCreditsPerConversation = $metrics.MeanEstimatedCreditsPerConversation
    TotalMessages                       = $metrics.TotalMessages
    TotalEstimatedCredits               = $metrics.TotalEstimatedCredits
    Anomaly                             = $anomaly
}
$record | ConvertTo-Json -Depth 6 | Set-Content -Path (Join-Path $reportDir 'summary.json') -Encoding utf8

# Append this period to the rolling history, capped at
# MaxBaselineHistoryPoints (oldest points fall off, not the newest --
# a static, unbounded history would let a stale baseline from a very
# different era of the agent's configuration keep suppressing real
# anomalies indefinitely).
$history = @($history) + $record
if (@($history).Count -gt $MaxBaselineHistoryPoints) {
    $history = @($history | Select-Object -Last $MaxBaselineHistoryPoints)
}
New-Item -ItemType Directory -Path (Split-Path $HistoryPath -Parent) -Force | Out-Null
$history | ConvertTo-Json -Depth 6 | Set-Content -Path $HistoryPath -Encoding utf8

Write-Host ""
Write-Host "Window: $windowStart -> $WindowEnd ($Environment)"
Write-Host "Conversations: $($metrics.ConversationCount)"
Write-Host "Mean messages/conversation: $($metrics.MeanMessagesPerConversation)"
Write-Host "Mean actions/conversation:  $($metrics.MeanActionsPerConversation)"
Write-Host "Mean ESTIMATED credits/conversation: $($metrics.MeanEstimatedCreditsPerConversation) (blended rate, illustrative placeholder -- CLAUDE.md rule 10)"
Write-Host "Anomaly verdict: $($anomaly.Verdict)"

switch ($anomaly.Verdict) {
    'ANOMALY' {
        $msg = "Cost-per-conversation is $([math]::Round($anomaly.PercentOverBaseline,1))% over its trailing baseline ($([math]::Round($anomaly.BaselineMean,2)) -> $([math]::Round($metrics.MeanEstimatedCreditsPerConversation,2)) estimated credits/conversation). Total spend and conversation volume alone would not necessarily have shown this -- check recent agent-configuration changes (new Actions, extra grounding calls, retries) before assuming this is legitimate growth."
        Write-Host "::error::$msg"
        $webhookUrl = ''
        if ($overlay.monitoring.alert_webhook_secret_name) {
            $webhookUrl = Get-KbSecret -SecretName $overlay.monitoring.alert_webhook_secret_name
        }
        Send-KbCostAlert -Environment $Environment -Anomaly $anomaly -CurrentMetrics $metrics -WebhookUrl $webhookUrl
        Write-Host "Report written to $reportDir"
        exit 1
    }
    'INSUFFICIENT_BASELINE' {
        Write-Host "::warning::Not enough baseline history yet ($($baselineValues.Count) of $MinBaselinePeriods minimum periods) -- this run's data point has been recorded but no anomaly verdict is possible yet. Expected on a fresh rollout or after a cache eviction, not a failure."
    }
    'NO_DATA' {
        Write-Host "::warning::No conversations found in this window -- either genuinely zero traffic, or the Application Insights query/schema assumptions are wrong. See Get-KbDefaultConversationCostQuery's docstring before trusting a silent zero."
    }
}

Write-Host "Report written to $reportDir"
