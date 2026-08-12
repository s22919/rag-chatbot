<#
    Shared functions for everything under evaluation/scripts/ — the
    Direct Line 3.0 conversation loop (originally written for
    run-eval.ps1, factored out here once test-permission-boundaries.ps1
    and test-revocation-propagation.ps1 needed the same logic, rather
    than duplicating ~150 lines across three scripts) plus the
    permission-boundary-specific pieces: ROPC user token acquisition,
    a delegated Graph Search check, and group revoke/restore wrappers
    around provisioning/modules/KbProvisioning.psm1's already-tested
    Sync-KbGroupMembers.

    CONFIDENCE LEVELS, most to least (read before trusting any report
    this produces):
      1. Direct Line 3.0 REST calls (start conversation / post
         activity / poll activities) — stable, well-documented Bot
         Framework API. High confidence.
      2. ROPC token acquisition and the Graph Search API call — both
         stable, well-documented OAuth2/Graph surfaces. High
         confidence in the MECHANISM; genuinely dependent on tenant-
         side prerequisites this repo cannot provision itself (see
         Get-KbEvalUserToken's docstring).
      3. Wait-KbEvalBotReply's quiet-period heuristic and
         Resolve-KbEvalLanguageChoiceValue's menu-navigation guess —
         carried over from run-eval.ps1's original caveats, unverified
         against a real agent's actual activity shape/pacing.
      4. Send-KbEvalSsoTokenExchange — BY FAR the least confident
         thing in this module, more uncertain than anything in
         run-eval.ps1. See its own docstring. Every script that uses
         it treats a failed exchange as grounds for marking a result
         INCONCLUSIVE, never as a clean pass.
#>

Set-StrictMode -Version Latest

$script:DirectLineBaseUrl = 'https://directline.botframework.com/v3/directline'
$script:EvalFromId = 'kb-eval-harness'

# ---------------------------------------------------------------------
# Direct Line conversation loop (shared by run-eval.ps1 and the
# permission-boundary scripts)
# ---------------------------------------------------------------------

function Start-KbEvalConversation {
    param([Parameter(Mandatory)][string]$Secret)
    $headers = @{ Authorization = "Bearer $Secret" }
    $resp = Invoke-RestMethod -Method Post -Uri "$script:DirectLineBaseUrl/conversations" -Headers $headers
    return [PSCustomObject]@{ ConversationId = $resp.conversationId; Token = $resp.token }
}

function Send-KbEvalActivity {
    param(
        [Parameter(Mandatory)][string]$ConversationId,
        [Parameter(Mandatory)][string]$Token,
        [Parameter(Mandatory)][string]$Text,
        [string]$Locale
    )
    $headers = @{ Authorization = "Bearer $Token"; 'Content-Type' = 'application/json' }
    $body = @{ type = 'message'; from = @{ id = $script:EvalFromId }; text = $Text }
    if ($Locale) { $body.locale = $Locale }
    Invoke-RestMethod -Method Post -Uri "$script:DirectLineBaseUrl/conversations/$ConversationId/activities" -Headers $headers -Body ($body | ConvertTo-Json -Depth 6) | Out-Null
}

function Send-KbEvalSsoTokenExchange {
    <#
        Attempts the Bot Framework SSO silent token-exchange protocol
        (https://learn.microsoft.com/azure/bot-service/bot-builder-
        concept-sso): posts an `invoke` activity of type
        'signin/tokenExchange' carrying the already-acquired user AAD
        token, so the bot can adopt that identity for the rest of the
        conversation without an interactive sign-in card.

        THIS IS THE SINGLE LEAST-CONFIDENT PIECE IN THIS MODULE. Two
        independent, stacked uncertainties, either of which alone
        would be enough to invalidate the attempt:
          1. Whether this agent has an Azure AD OAuth connection
             configured at all that supports token-exchange from a
             non-Teams channel like Direct Line. Teams' own SSO is
             silent by virtue of the Teams client itself, not this
             protocol -- nothing in this repo's CLAUDE.md or
             copilot-studio/agent/agent-config.yaml establishes that a
             SEPARATE, Direct-Line-usable OAuth connection exists for
             this agent. It may simply not.
          2. Even if (1) is true and the handshake succeeds, whether
             Copilot Studio's SharePoint knowledge-source retrieval
             actually runs on-behalf-of the exchanged user identity
             (true per-user content security trimming) versus always
             running under the agent's own service identity regardless
             of who's chatting is a DEEPER PLATFORM QUESTION this repo
             has never investigated or asserted anything about. If the
             latter, per-user permission boundaries would not be
             enforced by retrieval at all, and this whole test
             suite's premise would need to change to test whatever
             actually DOES enforce it (if anything).

        Because of both, NEITHER script that calls this treats a
        successful-looking exchange as proof identity was really
        established -- see each script's baseline-question sanity
        check, which is the actual integrity check this design relies
        on instead of trusting this function's return value alone.
    #>
    param(
        [Parameter(Mandatory)][string]$ConversationId,
        [Parameter(Mandatory)][string]$Token,
        [Parameter(Mandatory)][string]$ConnectionName,
        [Parameter(Mandatory)][string]$UserAadToken
    )
    $headers = @{ Authorization = "Bearer $Token"; 'Content-Type' = 'application/json' }
    $body = @{
        type  = 'invoke'
        name  = 'signin/tokenExchange'
        from  = @{ id = $script:EvalFromId }
        value = @{
            id           = [guid]::NewGuid().ToString()
            connectionName = $ConnectionName
            token        = $UserAadToken
        }
    }
    try {
        Invoke-RestMethod -Method Post -Uri "$script:DirectLineBaseUrl/conversations/$ConversationId/activities" -Headers $headers -Body ($body | ConvertTo-Json -Depth 6) -ErrorAction Stop | Out-Null
        return $true
    } catch {
        Write-Warning "SSO token-exchange attempt failed (this may just mean it isn't supported for this agent/channel -- see Send-KbEvalSsoTokenExchange's docstring): $($_.Exception.Message)"
        return $false
    }
}

function Get-KbEvalActivities {
    param(
        [Parameter(Mandatory)][string]$ConversationId,
        [Parameter(Mandatory)][string]$Token,
        [string]$Watermark
    )
    $headers = @{ Authorization = "Bearer $Token" }
    $uri = "$script:DirectLineBaseUrl/conversations/$ConversationId/activities"
    if ($Watermark) { $uri += "?watermark=$([uri]::EscapeDataString($Watermark))" }
    $resp = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers
    return [PSCustomObject]@{ Activities = @($resp.activities); Watermark = $resp.watermark }
}

function Wait-KbEvalBotReply {
    <#
        Polls once a second until MaxWaitSeconds elapses, stopping
        early once at least one bot activity has arrived and
        QuietSeconds have passed since the last new one -- a "the bot
        looks done" heuristic, since Direct Line has no explicit
        turn-completion signal. UNVERIFIED against this agent's actual
        response pacing (generative answers can legitimately take
        several seconds).
    #>
    param(
        [Parameter(Mandatory)][string]$ConversationId,
        [Parameter(Mandatory)][string]$Token,
        [string]$Watermark,
        [int]$MaxWaitSeconds = 30,
        [int]$QuietSeconds = 3
    )
    $deadline = (Get-Date).AddSeconds($MaxWaitSeconds)
    $lastActivityAt = $null
    $collected = @()
    $currentWatermark = $Watermark
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 1
        $poll = Get-KbEvalActivities -ConversationId $ConversationId -Token $Token -Watermark $currentWatermark
        $currentWatermark = $poll.Watermark
        $botActivities = @($poll.Activities | Where-Object { $_.from.id -ne $script:EvalFromId -and $_.type -eq 'message' })
        if ($botActivities.Count -gt 0) {
            $collected += $botActivities
            $lastActivityAt = Get-Date
        }
        if ($lastActivityAt -and ((Get-Date) - $lastActivityAt).TotalSeconds -ge $QuietSeconds) {
            break
        }
    }
    return [PSCustomObject]@{ Activities = $collected; Watermark = $currentWatermark }
}

function Resolve-KbEvalLanguageChoiceValue {
    <#
        Best-effort menu navigation for the initial greeting/language-
        preference exchange. Looks at the LAST bot activity for a
        suggestedActions list or an Adaptive Card's actions, and
        returns the value/title of whichever one looks like the target
        language. Returns $null if nothing recognizable is present.
        UNVERIFIED against the real activity shape this agent's Direct
        Line channel actually produces for a card or a
        ClosedListEntity question.
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][array]$Activities,
        [Parameter(Mandatory)][ValidateSet('en', 'pl')][string]$Language
    )
    if ($Activities.Count -eq 0) { return $null }
    $last = $Activities[-1]
    $candidates = @()
    if ($last.suggestedActions -and $last.suggestedActions.actions) {
        $candidates += $last.suggestedActions.actions
    }
    foreach ($att in @($last.attachments)) {
        if ($att.content -and $att.content.actions) {
            $candidates += $att.content.actions
        }
    }
    $matchTerms = if ($Language -eq 'en') { @('english', 'en') } else { @('polski', 'pl') }
    foreach ($c in $candidates) {
        $label = "$($c.title) $($c.value)".ToLowerInvariant()
        foreach ($term in $matchTerms) {
            if ($label -like "*$term*") {
                if ($c.value) { return $c.value }
                return $c.title
            }
        }
    }
    return $null
}

function Invoke-KbEvalConversationTurn {
    <#
        Full turn against the published agent, as one identity: starts
        a fresh conversation, attempts the SSO exchange if a
        UserAadToken/SsoConnectionName pair is supplied (skipped
        entirely for the anonymous/synthetic identity run-eval.ps1
        uses), drains up to 3 rounds of initial menu prompts, sends
        Question, and returns the collected reply text + raw
        activities. Does NOT compute pass/fail -- callers decide what
        "correct" means for their own case (a hallucination-sampling
        case vs. a permission-boundary baseline vs. an out-of-scope
        probe all need different verdicts checked against the same raw
        reply).
    #>
    param(
        [Parameter(Mandatory)][string]$DirectLineSecret,
        [Parameter(Mandatory)][string]$Question,
        [Parameter(Mandatory)][ValidateSet('en', 'pl')][string]$Language,
        [string]$UserAadToken,
        [string]$SsoConnectionName,
        [int]$MaxWaitSeconds = 30,
        [int]$QuietSeconds = 3
    )

    $locale = if ($Language -eq 'pl') { 'pl-PL' } else { 'en-US' }
    $conv = Start-KbEvalConversation -Secret $DirectLineSecret
    $watermark = $null
    $ssoAttempted = $false
    $ssoAccepted = $false

    if ($UserAadToken -and $SsoConnectionName) {
        $ssoAttempted = $true
        $ssoAccepted = Send-KbEvalSsoTokenExchange -ConversationId $conv.ConversationId -Token $conv.Token -ConnectionName $SsoConnectionName -UserAadToken $UserAadToken
    }

    for ($i = 0; $i -lt 3; $i++) {
        $initial = Wait-KbEvalBotReply -ConversationId $conv.ConversationId -Token $conv.Token -Watermark $watermark -MaxWaitSeconds 10 -QuietSeconds 2
        $watermark = $initial.Watermark
        $choice = Resolve-KbEvalLanguageChoiceValue -Activities $initial.Activities -Language $Language
        if (-not $choice) { break }
        Send-KbEvalActivity -ConversationId $conv.ConversationId -Token $conv.Token -Text $choice -Locale $locale
    }

    Send-KbEvalActivity -ConversationId $conv.ConversationId -Token $conv.Token -Text $Question -Locale $locale
    $reply = Wait-KbEvalBotReply -ConversationId $conv.ConversationId -Token $conv.Token -Watermark $watermark -MaxWaitSeconds $MaxWaitSeconds -QuietSeconds $QuietSeconds
    $responseText = (@($reply.Activities | ForEach-Object { $_.text } | Where-Object { $_ })) -join "`n`n"

    return [PSCustomObject]@{
        ConversationId = $conv.ConversationId
        SsoAttempted   = $ssoAttempted
        SsoAccepted    = $ssoAccepted
        ResponseText   = $responseText
        Activities     = $reply.Activities
    }
}

# ---------------------------------------------------------------------
# Mechanical response checks (shared by run-eval.ps1 and the
# permission-boundary scripts)
# ---------------------------------------------------------------------

function Get-KbEvalDetectedVerdict {
    <#
        Mechanical check of the mandated FOUND/NOT-FOUND declaration
        (agent/instructions.en.md / instructions.pl.md, CLAUDE.md rule
        22) -- every response must OPEN with an explicit Yes/No (Tak/
        Nie). This is a format check, not a correctness judgment.
    #>
    param([string]$ResponseText)
    if (-not $ResponseText) { return 'unknown' }
    $trimmed = $ResponseText.Trim()
    if ($trimmed -imatch '^(yes|tak)\b') { return 'found' }
    if ($trimmed -imatch '^(no|nie)\b') { return 'not_found' }
    return 'unknown'
}

function Test-KbEvalKeyFacts {
    <# Case-insensitive substring presence check, one result per key fact -- not a semantic/paraphrase match. #>
    param([string]$ResponseText, [string[]]$KeyFacts)
    $results = @()
    foreach ($fact in @($KeyFacts)) {
        $found = [bool]($ResponseText -and $fact -and $ResponseText.ToLowerInvariant().Contains($fact.ToLowerInvariant()))
        $results += [PSCustomObject]@{ Fact = $fact; Found = $found }
    }
    return $results
}

function Test-KbEvalSourceDocumentMentioned {
    <#
        Case-insensitive substring search for ExpectedSourceDocument
        across the response text and any attachment payloads. Returns
        $null (not applicable) when ExpectedSourceDocument isn't set.
    #>
    param([string]$ResponseText, [array]$Activities, [string]$ExpectedSourceDocument)
    if (-not $ExpectedSourceDocument) { return $null }
    $haystack = [string]$ResponseText
    foreach ($a in @($Activities)) {
        foreach ($att in @($a.attachments)) {
            $haystack += ' ' + ($att | ConvertTo-Json -Depth 6 -Compress)
        }
    }
    return [bool]($haystack.ToLowerInvariant().Contains($ExpectedSourceDocument.ToLowerInvariant()))
}

function Get-KbEvalCasePassed {
    param($CaseResult)
    return [bool]($CaseResult.VerdictMatch -and $CaseResult.KeyFactsAllFound -and ($CaseResult.SourceDocumentMentioned -ne $false) -and -not $CaseResult.Error)
}

function Get-KbEvalWilsonInterval {
    <#
        Wilson score confidence interval for a binomial proportion —
        standard, well-documented statistics (not project-specific
        guesswork), used by measure-hallucination-rate.ps1 to show how
        much a small sample size (typically a few dozen adversarial
        cases, not thousands) should widen how confidently the point-
        estimate rate is read. Pure function, no dependencies.

        Returns fractions (0-1), not percentages -- multiply by 100 for
        display. Chosen over a naive normal approximation because it
        stays well-behaved at the small n and rates near 0% this
        script expects to see in practice (a hallucination rate close
        to 0 with n=20 is exactly where a naive interval would
        misbehave, e.g. producing a negative lower bound).
    #>
    param(
        [Parameter(Mandatory)][int]$Successes,
        [Parameter(Mandatory)][int]$Total,
        [double]$Z = 1.959963985
    )
    if ($Total -le 0) { return [PSCustomObject]@{ Lower = $null; Upper = $null } }
    $phat = $Successes / $Total
    $z2 = $Z * $Z
    $denominator = 1 + ($z2 / $Total)
    $center = $phat + ($z2 / (2 * $Total))
    $adjustment = $Z * [math]::Sqrt((($phat * (1 - $phat)) + ($z2 / (4 * $Total))) / $Total)
    $lower = [math]::Max(0.0, ($center - $adjustment) / $denominator)
    $upper = [math]::Min(1.0, ($center + $adjustment) / $denominator)
    return [PSCustomObject]@{ Lower = $lower; Upper = $upper }
}

# ---------------------------------------------------------------------
# Permission-boundary specific: real per-user Entra identity + Graph
# Search, and group revoke/restore for the propagation-lag test
# ---------------------------------------------------------------------

function Get-KbEvalUserToken {
    <#
        Resource Owner Password Credentials (ROPC) OAuth2 flow --
        stable, documented (https://learn.microsoft.com/azure/active-
        directory/develop/v2-oauth-ropc-grant), but genuinely
        dependent on tenant-side prerequisites THIS REPO CANNOT
        PROVISION, and deliberately shouldn't try to, since granting
        them tenant-wide would itself be a security regression:
          - The app registration named by ClientId must have "Allow
            public client flows" enabled.
          - Conditional Access must NOT require MFA for the specific
            break-glass test accounts this calls -- ROPC cannot
            satisfy an MFA challenge. Do not exempt real users' MFA
            requirement to make this work; provision DEDICATED test
            accounts for exactly this purpose and scope any CA
            exemption to only those accounts' object IDs.
          - Legacy authentication must not be blocked tenant-wide in a
            way that also blocks ROPC specifically (distinct from
            blocking POP3/IMAP/SMTP legacy auth, but Conditional
            Access policies sometimes lump both together).
        None of this is provisioned by this repo -- treat it as a
        prerequisite to confirm with whoever owns Conditional Access
        before this function will work at all, the same posture as
        "the Direct Line channel must already be enabled" elsewhere in
        evaluation/.
    #>
    param(
        [Parameter(Mandatory)][string]$TenantId,
        [Parameter(Mandatory)][string]$ClientId,
        [Parameter(Mandatory)][string]$UserPrincipalName,
        [Parameter(Mandatory)][string]$Password,
        [string]$Scope = 'https://graph.microsoft.com/.default openid profile'
    )
    $body = @{
        grant_type = 'password'
        client_id  = $ClientId
        username   = $UserPrincipalName
        password   = $Password
        scope      = $Scope
    }
    $resp = Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" -Body $body -ContentType 'application/x-www-form-urlencoded'
    return $resp.access_token
}

function Test-KbEvalGraphSearchFindsText {
    <#
        Delegated (as-the-user) call to the Microsoft Search API
        (https://learn.microsoft.com/graph/search-concept-overview) --
        the actual SharePoint ACL/security-trimming boundary this
        whole test suite cares about, independent of anything Copilot-
        Studio-specific. High confidence in the MECHANISM (standard,
        documented Graph API); the response shape is inspected via a
        generic JSON substring search rather than a strict schema
        parse, so it degrades gracefully rather than throwing if the
        exact hit-object shape differs from what's assumed here.
    #>
    param(
        [Parameter(Mandatory)][string]$UserToken,
        [Parameter(Mandatory)][string]$SearchText
    )
    $headers = @{ Authorization = "Bearer $UserToken"; 'Content-Type' = 'application/json' }
    $body = @{
        requests = @(
            @{
                entityTypes = @('driveItem')
                query       = @{ queryString = $SearchText }
            }
        )
    }
    $resp = Invoke-RestMethod -Method Post -Uri 'https://graph.microsoft.com/v1.0/search/query' -Headers $headers -Body ($body | ConvertTo-Json -Depth 8)
    $raw = $resp | ConvertTo-Json -Depth 12 -Compress
    return [bool]($raw.ToLowerInvariant().Contains($SearchText.ToLowerInvariant()))
}

function Get-KbEvalGroupIdForScope {
    <# Looks up an environment overlay's resolved object ID for grp-kb-<ScopePath>-<Role>. Throws if not yet resolved -- same "fail loudly on a missing ID" posture as the rest of this repo. #>
    param(
        [Parameter(Mandatory)]$Overlay,
        [Parameter(Mandatory)][string]$ScopePath,
        [Parameter(Mandatory)][ValidateSet('administrator', 'consumer')][string]$Role
    )
    $groupName = "grp-kb-$ScopePath-$Role"
    $groupId = $Overlay.entra_group_object_ids[$groupName]
    if (-not $groupId) {
        throw "No resolved object ID for '$groupName' in this environment's overlay -- has 02-provision-entra-groups.ps1 run yet?"
    }
    return $groupId
}

function Remove-KbEvalUserFromGroup {
    <# Thin wrapper around KbProvisioning.psm1's Sync-KbGroupMembers -- reuses its tested add/remove machinery rather than a second, parallel Graph call. #>
    param([Parameter(Mandatory)][string]$GroupId, [Parameter(Mandatory)][string]$UserId)
    $current = @(Get-MgGroupMember -GroupId $GroupId -All -ErrorAction Stop | ForEach-Object { $_.Id })
    $desired = @($current | Where-Object { $_ -ne $UserId })
    return Sync-KbGroupMembers -GroupId $GroupId -DesiredUserIds $desired
}

function Add-KbEvalUserToGroup {
    <# Restores membership after a revocation test -- see Remove-KbEvalUserFromGroup. #>
    param([Parameter(Mandatory)][string]$GroupId, [Parameter(Mandatory)][string]$UserId)
    $current = @(Get-MgGroupMember -GroupId $GroupId -All -ErrorAction Stop | ForEach-Object { $_.Id })
    $desired = @($current + $UserId | Select-Object -Unique)
    return Sync-KbGroupMembers -GroupId $GroupId -DesiredUserIds $desired
}

Export-ModuleMember -Function `
    Start-KbEvalConversation, `
    Send-KbEvalActivity, `
    Send-KbEvalSsoTokenExchange, `
    Get-KbEvalActivities, `
    Wait-KbEvalBotReply, `
    Resolve-KbEvalLanguageChoiceValue, `
    Invoke-KbEvalConversationTurn, `
    Get-KbEvalDetectedVerdict, `
    Test-KbEvalKeyFacts, `
    Test-KbEvalSourceDocumentMentioned, `
    Get-KbEvalCasePassed, `
    Get-KbEvalWilsonInterval, `
    Get-KbEvalUserToken, `
    Test-KbEvalGraphSearchFindsText, `
    Get-KbEvalGroupIdForScope, `
    Remove-KbEvalUserFromGroup, `
    Add-KbEvalUserToGroup
