<#
    Shared functions for monitoring/scripts/measure-cost-per-
    conversation.ps1 — pulling Copilot Studio agent telemetry from
    Application Insights and turning it into a per-conversation cost
    signal, distinct from (and complementary to) total-spend
    monitoring. See docs/requirements/cost-anomaly-monitoring-design-
    note.md for why per-conversation, not just total spend.

    CONFIDENCE LEVELS, most to least (read before trusting a report
    this produces):
      1. The Application Insights REST Query API itself
         (api.applicationinsights.io, api-key auth) — stable,
         documented Microsoft surface. High confidence in the
         MECHANISM (Invoke-KbAppInsightsQuery, ConvertFrom-
         KbAppInsightsTable).
      2. Get-KbCostAnomaly's statistics (trailing mean, percent-over-
         baseline) — standard, well-understood, no project-specific
         guesswork, same tier as evaluation's Get-KbEvalWilsonInterval.
      3. Get-KbConversationCostMetrics' BlendedCreditsPerMessage
         default (3.2) — reused directly from docs/cost-model/
         copilot-studio-agent-cost-model.md's blended-average figure,
         which CLAUDE.md rule 10 already flags as an illustrative
         placeholder, not a verified current rate. Anything this
         function reports as "estimated credits" inherits that
         placeholder status — it is a relative trend signal for
         anomaly detection, not an audited spend figure.
      4. Get-KbDefaultConversationCostQuery's KQL — BY FAR the least
         confident thing in this module. The exact event name(s) and
         custom-dimension property name Copilot Studio's own
         Application Insights integration emits for a conversation ID
         are UNVERIFIED against a real tenant. See that function's own
         docstring before trusting it verbatim; the same "confirm
         against a real environment before trusting it" discipline
         this repo already applies to every other Copilot-Studio-
         adjacent schema guess (e.g. the hand-authored Topic YAML
         files).
      5. Send-KbCostAlert's webhook payload — a deliberately generic
         JSON body, no vendor (Teams/Slack/PagerDuty) assumed since
         none is confirmed as in use for this project. Adapt the body
         shape to whatever your receiving system actually expects.
#>

Set-StrictMode -Version Latest

function Get-KbDefaultConversationCostQuery {
    <#
        Returns the KQL this script runs against Application Insights
        to get per-conversation message/action counts for a window.

        UNVERIFIED: the event name(s) ('BotMessageReceived',
        'BotMessageSend', 'ActionInvoked') and the customDimensions
        property name ('conversationId') below are the conventional
        names Bot Framework / Copilot Studio telemetry is documented
        to use in most public examples, not something confirmed
        against a real deployment of THIS agent. Confirm by enabling
        Analytics > Application Insights for the agent in the maker
        portal, sending it a few real messages, and inspecting one
        actual customEvents row in the target Application Insights
        resource (Logs blade, `customEvents | take 20`) before
        trusting this verbatim.
    #>
    param(
        [Parameter(Mandatory)][datetime]$Start,
        [Parameter(Mandatory)][datetime]$End
    )
    $startIso = $Start.ToUniversalTime().ToString('o')
    $endIso = $End.ToUniversalTime().ToString('o')
    return @"
customEvents
| where timestamp between (datetime($startIso) .. datetime($endIso))
| where name in ('BotMessageReceived', 'BotMessageSend', 'ActionInvoked')
| extend conversationId = tostring(customDimensions['conversationId'])
| where isnotempty(conversationId)
| summarize MessageCount = countif(name in ('BotMessageReceived', 'BotMessageSend')),
            ActionCount  = countif(name == 'ActionInvoked')
          by conversationId
"@
}

function Invoke-KbAppInsightsQuery {
    <#
        Calls the Application Insights REST Query API (api-key auth) —
        stable, documented surface. Returns the raw parsed response
        (tables/columns/rows), not yet reshaped — see
        ConvertFrom-KbAppInsightsTable.
    #>
    param(
        [Parameter(Mandatory)][string]$AppId,
        [Parameter(Mandatory)][string]$ApiKey,
        [Parameter(Mandatory)][string]$Query
    )
    $uri = "https://api.applicationinsights.io/v1/apps/$AppId/query"
    $headers = @{ 'x-api-key' = $ApiKey }
    $body = @{ query = $Query } | ConvertTo-Json
    return Invoke-RestMethod -Uri $uri -Method Post -Headers $headers -Body $body -ContentType 'application/json'
}

function ConvertFrom-KbAppInsightsTable {
    <#
        Pure. Reshapes Application Insights' {tables:[{columns:
        [{name}], rows:[[...]]}]} response shape into an array of
        PSCustomObjects keyed by column name — the fully unit-
        testable part of the round trip, independent of the live
        query call.
    #>
    param([Parameter(Mandatory)]$QueryResult)
    $table = @($QueryResult.tables) | Select-Object -First 1
    if (-not $table) { return @() }
    $columnNames = @($table.columns | ForEach-Object { $_.name })
    $result = @()
    foreach ($row in @($table.rows)) {
        $obj = [ordered]@{}
        for ($i = 0; $i -lt $columnNames.Count; $i++) { $obj[$columnNames[$i]] = $row[$i] }
        $result += [PSCustomObject]$obj
    }
    return $result
}

function Get-KbConversationCostMetrics {
    <#
        Pure. Takes per-conversation rows (ConversationId,
        MessageCount, ActionCount — from ConvertFrom-
        KbAppInsightsTable) and computes per-conversation summary
        statistics: mean messages/conversation, mean actions/
        conversation, and mean ESTIMATED credits/conversation
        (MessageCount * BlendedCreditsPerMessage).

        Deliberately does NOT try to classify individual messages by
        interaction type (classic / ungrounded / grounded, per the
        cost model's unit table) — Application Insights' event schema
        for this agent has no confirmed way to distinguish those (see
        this module's confidence-level note), so this function applies
        one blended rate across all messages rather than pretending to
        a precision the input data doesn't actually support.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][array]$ConversationRows,
        [double]$BlendedCreditsPerMessage = 3.2
    )
    $count = @($ConversationRows).Count
    if ($count -eq 0) {
        return [PSCustomObject]@{
            ConversationCount                   = 0
            MeanMessagesPerConversation         = $null
            MeanActionsPerConversation          = $null
            MeanEstimatedCreditsPerConversation = $null
            TotalMessages                       = 0
            TotalEstimatedCredits               = 0.0
        }
    }
    $totalMessages = ($ConversationRows | Measure-Object -Property MessageCount -Sum).Sum
    $totalActions  = ($ConversationRows | Measure-Object -Property ActionCount -Sum).Sum
    $totalCredits  = $totalMessages * $BlendedCreditsPerMessage
    return [PSCustomObject]@{
        ConversationCount                   = $count
        MeanMessagesPerConversation         = $totalMessages / $count
        MeanActionsPerConversation          = $totalActions / $count
        MeanEstimatedCreditsPerConversation = $totalCredits / $count
        TotalMessages                       = $totalMessages
        TotalEstimatedCredits               = $totalCredits
    }
}

function Get-KbCostAnomaly {
    <#
        Pure. Compares CurrentMetrics (a Get-KbConversationCostMetrics
        result) against a trailing baseline series of past periods'
        MeanEstimatedCreditsPerConversation values — deliberately NOT
        total spend or total credits, per this module's whole reason
        for existing: total spend can look flat even as per-
        conversation cost climbs, if conversation volume happens to be
        falling for an unrelated reason in the same window.

        Flags ANOMALY only when the current period's per-conversation
        figure exceeds the trailing mean by more than ThresholdPercent
        AND at least MinBaselinePeriods historical points already
        exist — a verdict computed from a 1-2 point baseline is noise,
        not a signal, so this returns INSUFFICIENT_BASELINE instead of
        guessing.
    #>
    param(
        [Parameter(Mandatory)]$CurrentMetrics,
        [double[]]$BaselineHistory = @(),
        [double]$ThresholdPercent = 50.0,
        [int]$MinBaselinePeriods = 3
    )
    $current = $CurrentMetrics.MeanEstimatedCreditsPerConversation
    if ($null -eq $current) {
        return [PSCustomObject]@{ Verdict = 'NO_DATA'; IsAnomaly = $false; BaselineMean = $null; PercentOverBaseline = $null }
    }
    if (@($BaselineHistory).Count -lt $MinBaselinePeriods) {
        return [PSCustomObject]@{ Verdict = 'INSUFFICIENT_BASELINE'; IsAnomaly = $false; BaselineMean = $null; PercentOverBaseline = $null }
    }
    $baselineMean = ($BaselineHistory | Measure-Object -Average).Average
    if ($baselineMean -le 0) {
        return [PSCustomObject]@{ Verdict = 'INSUFFICIENT_BASELINE'; IsAnomaly = $false; BaselineMean = $baselineMean; PercentOverBaseline = $null }
    }
    $percentOver = (($current - $baselineMean) / $baselineMean) * 100.0
    $isAnomaly = $percentOver -gt $ThresholdPercent
    return [PSCustomObject]@{
        Verdict              = if ($isAnomaly) { 'ANOMALY' } else { 'NORMAL' }
        IsAnomaly            = $isAnomaly
        BaselineMean         = $baselineMean
        PercentOverBaseline  = $percentOver
    }
}

function Send-KbCostAlert {
    <#
        Best-effort webhook notification — a generic JSON POST, no
        vendor assumed. A blank WebhookUrl is a deliberate no-op, not
        an error: the GitHub Actions ::error:: annotation and non-zero
        exit code the calling script already produces work with zero
        configuration; this webhook is an optional addition on top.
        Per CLAUDE.md rule 8, treat the URL itself as sensitive (a Key
        Vault secret NAME, resolved by the caller via Get-KbSecret,
        never a literal) — it's a bearer credential for whoever
        receives it.
    #>
    param(
        [Parameter(Mandatory)][string]$Environment,
        [Parameter(Mandatory)]$Anomaly,
        [Parameter(Mandatory)]$CurrentMetrics,
        [string]$WebhookUrl
    )
    if ([string]::IsNullOrWhiteSpace($WebhookUrl)) {
        Write-Host "No alert webhook configured (monitoring.alert_webhook_secret_name is blank) -- skipping proactive notification. The CI ::error:: annotation and non-zero exit code are still the primary signal."
        return
    }
    $creditsPerConvo = [math]::Round([double]$CurrentMetrics.MeanEstimatedCreditsPerConversation, 2)
    $percentOver = [math]::Round([double]$Anomaly.PercentOverBaseline, 1)
    $baseline = [math]::Round([double]$Anomaly.BaselineMean, 2)
    $payload = @{
        text = "Cost-per-conversation anomaly in '$Environment': $creditsPerConvo estimated credits/conversation, $percentOver% over the trailing baseline of $baseline. Total spend/volume may look unremarkable -- check recent agent-configuration changes (new Actions, extra grounding calls, retries) before assuming this is legitimate growth."
    } | ConvertTo-Json
    try {
        Invoke-RestMethod -Uri $WebhookUrl -Method Post -Body $payload -ContentType 'application/json' | Out-Null
    } catch {
        Write-Host "::warning::Failed to post cost alert to webhook: $($_.Exception.Message)"
    }
}

Export-ModuleMember -Function Get-KbDefaultConversationCostQuery, Invoke-KbAppInsightsQuery, ConvertFrom-KbAppInsightsTable, Get-KbConversationCostMetrics, Get-KbCostAnomaly, Send-KbCostAlert
