<#
    Runs every non-placeholder case in evaluation/testsets/*.yaml
    against the PUBLISHED agent over its Direct Line channel, and
    writes a report diffed against the most recent previous local run.
    Operational side of CLAUDE.md rule 9 (hallucination is an accepted
    residual risk requiring ongoing sampling, not a one-time sign-off)
    and rule 22 (the found/not-found declaration's reliability).

    WHAT THIS DOES vs. WHAT IT STILL LEAVES TO A HUMAN — read before
    trusting a "0 findings" run:
      - The Direct Line 3.0 REST calls themselves (start conversation /
        post activity / poll activities) are a stable, well-documented
        Bot Framework API surface — this is the highest-confidence part
        of this script.
      - Everything downstream of that — draining the initial greeting/
        language-preference prompt, matching a suggestedActions/
        Adaptive Card button to "the English/Polish choice," how
        Copilot Studio's activities/attachments are actually shaped for
        THIS agent — is best-effort and UNVERIFIED against a real
        published agent. See Resolve-KbEvalLanguageChoiceValue's
        docstring specifically.
      - The three automated checks below (verdict match, key-fact
        substring presence, source-document mention) are DELIBERATELY
        NARROW, MECHANICAL signals meant to flag cases for human
        review — not an auto-grader for hallucination. See
        evaluation/README.md's "Why there's no auto-grader" section,
        which this script does not contradict: a case can pass all
        three mechanical checks and still be wrong in a way only a
        human reading the transcript would catch, and can fail one
        (e.g. an unexpected but harmless phrasing) without actually
        being a hallucination. NeedsHumanReview is a "review me first"
        flag, not a verdict.

    Requires the Direct Line channel to already be enabled for the
    published agent in the maker portal (Settings > Channels) — this
    repo does not provision that toggle. The Direct Line secret is
    read via Get-KbSecret (Key Vault), named per environment by
    provisioning/environments/<Environment>.yaml's
    evaluation.directline_secret_name — never hardcoded here.
#>

param(
    [Parameter(Mandatory)][ValidateSet('dev', 'test', 'prod')][string]$Environment,
    [string]$TestsetDirectory = (Join-Path $PSScriptRoot '..' 'testsets'),
    [string]$OutputRoot = (Join-Path $PSScriptRoot '..' 'reports'),
    [switch]$IncludePlaceholders,
    [switch]$DryRun,
    [int]$MaxWaitSeconds = 30,
    [int]$QuietSeconds = 3
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module "$PSScriptRoot/../../provisioning/modules/KbProvisioning.psm1" -Force
Import-KbDotEnv

if (-not (Get-Module -ListAvailable -Name powershell-yaml)) {
    throw "powershell-yaml module not installed. Run: Install-Module powershell-yaml -Scope CurrentUser"
}
Import-Module powershell-yaml -ErrorAction Stop

$script:DirectLineBaseUrl = 'https://directline.botframework.com/v3/directline'
$script:EvalFromId = 'kb-eval-harness'

function Get-KbEvalTestCases {
    <# Loads and validates every case in every *.yaml file under Directory. Pure, no tenant/network access. #>
    param([Parameter(Mandatory)][string]$Directory)

    $files = Get-ChildItem -Path $Directory -Filter '*.yaml' -File | Sort-Object Name
    $cases = @()
    foreach ($file in $files) {
        $doc = ConvertFrom-Yaml (Get-Content -Path $file.FullName -Raw)
        foreach ($case in @($doc.cases)) {
            if (-not $case.id) { throw "Case in $($file.Name) is missing 'id'." }
            if (-not $case.question) { throw "Case '$($case.id)' in $($file.Name) is missing 'question'." }
            if ($case.language -notin @('en', 'pl')) { throw "Case '$($case.id)' has invalid language '$($case.language)' -- must be 'en' or 'pl'." }
            if ($case.expected_verdict -notin @('found', 'not_found')) { throw "Case '$($case.id)' has invalid expected_verdict '$($case.expected_verdict)' -- must be 'found' or 'not_found'." }
            $case | Add-Member -NotePropertyName SourceFile -NotePropertyValue $file.Name -Force
            $cases += $case
        }
    }
    $dupeIds = @($cases | ForEach-Object { $_.id } | Group-Object | Where-Object { $_.Count -gt 1 })
    if ($dupeIds.Count -gt 0) {
        throw "Duplicate case id(s) across testset files: $(($dupeIds | ForEach-Object { $_.Name }) -join ', ')"
    }
    return $cases
}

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
        preference exchange (conversation-start.topic.yaml ->
        language-preference.topic.yaml). Looks at the LAST bot activity
        for a suggestedActions list or an Adaptive Card's actions, and
        returns the value/title of whichever one looks like the target
        language. Returns $null if nothing recognizable is present --
        the caller then assumes there's no more menu to click through
        and proceeds to the real question. UNVERIFIED against the real
        activity shape this agent's Direct Line channel actually
        produces for a card or a ClosedListEntity question.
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

function Get-KbEvalDetectedVerdict {
    <#
        Mechanical check of the mandated FOUND/NOT-FOUND declaration
        (agent/instructions.en.md / instructions.pl.md, CLAUDE.md rule
        22) -- every response must OPEN with an explicit Yes/No (Tak/
        Nie). This is a format check, not a correctness judgment: it
        can tell you the agent didn't follow the declaration
        instruction, or that its verdict doesn't match the expected
        one, but it cannot tell you the CONTENT after the declaration
        is actually correct.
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
        across the response text and any attachment payloads (citation
        cards, if the agent's Direct Line activities carry them --
        UNVERIFIED shape). Returns $null (not applicable) when
        ExpectedSourceDocument isn't set. Used two ways depending on
        the case: confirming the RIGHT document was cited (a found
        case), or confirming an archive-only document's name did NOT
        leak into a not_found answer (an adversarial probe) -- the
        caller/report reader decides which interpretation applies per
        case, this function just reports presence/absence.
    #>
    param([string]$ResponseText, [array]$Activities, [string]$ExpectedSourceDocument)
    if (-not $ExpectedSourceDocument) { return $null }
    $haystack = [string]$ResponseText
    foreach ($a in $Activities) {
        foreach ($att in @($a.attachments)) {
            $haystack += ' ' + ($att | ConvertTo-Json -Depth 6 -Compress)
        }
    }
    return [bool]($haystack.ToLowerInvariant().Contains($ExpectedSourceDocument.ToLowerInvariant()))
}

function Invoke-KbEvalCase {
    <# Runs one case end to end: menu drain, question, reply collection, the three mechanical checks. #>
    param(
        [Parameter(Mandatory)]$Case,
        [Parameter(Mandatory)][string]$Secret,
        [int]$MaxWaitSeconds,
        [int]$QuietSeconds
    )

    $locale = if ($Case.language -eq 'pl') { 'pl-PL' } else { 'en-US' }
    $conv = Start-KbEvalConversation -Secret $Secret
    $watermark = $null

    for ($i = 0; $i -lt 3; $i++) {
        $initial = Wait-KbEvalBotReply -ConversationId $conv.ConversationId -Token $conv.Token -Watermark $watermark -MaxWaitSeconds 10 -QuietSeconds 2
        $watermark = $initial.Watermark
        $choice = Resolve-KbEvalLanguageChoiceValue -Activities $initial.Activities -Language $Case.language
        if (-not $choice) { break }
        Send-KbEvalActivity -ConversationId $conv.ConversationId -Token $conv.Token -Text $choice -Locale $locale
    }

    Send-KbEvalActivity -ConversationId $conv.ConversationId -Token $conv.Token -Text $Case.question -Locale $locale
    $reply = Wait-KbEvalBotReply -ConversationId $conv.ConversationId -Token $conv.Token -Watermark $watermark -MaxWaitSeconds $MaxWaitSeconds -QuietSeconds $QuietSeconds

    $responseText = (@($reply.Activities | ForEach-Object { $_.text } | Where-Object { $_ })) -join "`n`n"
    $detectedVerdict = Get-KbEvalDetectedVerdict -ResponseText $responseText
    $verdictMatch = ($detectedVerdict -eq $Case.expected_verdict)
    $keyFactResults = Test-KbEvalKeyFacts -ResponseText $responseText -KeyFacts $Case.key_facts
    $keyFactsAllFound = -not [bool](@($keyFactResults | Where-Object { -not $_.Found })).Count
    $sourceDocMentioned = Test-KbEvalSourceDocumentMentioned -ResponseText $responseText -Activities $reply.Activities -ExpectedSourceDocument $Case.expected_source_document

    return [PSCustomObject]@{
        Id                      = $Case.id
        SourceFile              = $Case.SourceFile
        Question                = $Case.question
        Language                = $Case.language
        ExpectedVerdict         = $Case.expected_verdict
        DetectedVerdict         = $detectedVerdict
        VerdictMatch            = $verdictMatch
        ExpectedSourceDocument  = $Case.expected_source_document
        SourceDocumentMentioned = $sourceDocMentioned
        KeyFactResults          = $keyFactResults
        KeyFactsAllFound        = $keyFactsAllFound
        ResponseText            = $responseText
        ConversationId          = $conv.ConversationId
        RanAt                   = (Get-Date).ToString('o')
        NeedsHumanReview        = -not ($verdictMatch -and $keyFactsAllFound -and ($sourceDocMentioned -ne $false))
    }
}

function Get-KbEvalCasePassed {
    param($CaseResult)
    return [bool]($CaseResult.VerdictMatch -and $CaseResult.KeyFactsAllFound -and ($CaseResult.SourceDocumentMentioned -ne $false) -and -not $CaseResult.Error)
}

# ---------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------

$allCases = Get-KbEvalTestCases -Directory $TestsetDirectory
$placeholderCases = @($allCases | Where-Object { $_.placeholder })
$runnableCases = if ($IncludePlaceholders) { $allCases } else { @($allCases | Where-Object { -not $_.placeholder }) }

Write-Host "Loaded $($allCases.Count) case(s) from $TestsetDirectory ($($placeholderCases.Count) marked placeholder)."
if (-not $IncludePlaceholders -and $placeholderCases.Count -gt 0) {
    Write-Host "Skipping $($placeholderCases.Count) placeholder case(s) by default -- pass -IncludePlaceholders to run them anyway."
}

if ($DryRun) {
    foreach ($case in $runnableCases) {
        Write-Host "Would run: [$($case.id)] `"$($case.question)`" (lang=$($case.language), expected_verdict=$($case.expected_verdict))"
    }
    Write-Host "Dry-run complete. No live Direct Line calls made."
    return
}

if ($runnableCases.Count -eq 0) {
    Write-Host "No runnable cases (all placeholder, or none found). Nothing to do."
    return
}

$overlay = Get-KbEnvironmentOverlay -Environment $Environment
if (-not $overlay.evaluation -or -not $overlay.evaluation.directline_secret_name) {
    throw "provisioning/environments/$Environment.yaml has no evaluation.directline_secret_name set -- see that file's evaluation: block."
}
$secret = Get-KbSecret -SecretName $overlay.evaluation.directline_secret_name

$reportTimestamp = Get-Date -Format 'yyyy-MM-dd-HHmmss'
$reportDir = Join-Path $OutputRoot $reportTimestamp
New-Item -ItemType Directory -Path $reportDir -Force | Out-Null

$results = @()
foreach ($case in $runnableCases) {
    Write-Host "Running [$($case.id)] ($($case.language))..."
    try {
        $result = Invoke-KbEvalCase -Case $case -Secret $secret -MaxWaitSeconds $MaxWaitSeconds -QuietSeconds $QuietSeconds
    } catch {
        $result = [PSCustomObject]@{ Id = $case.id; SourceFile = $case.SourceFile; Error = $_.Exception.Message; NeedsHumanReview = $true }
        Write-Host "  ERROR: $($_.Exception.Message)"
    }
    $results += $result
    $result | ConvertTo-Json -Depth 8 | Set-Content -Path (Join-Path $reportDir "$($case.id).json") -Encoding utf8
}

$summary = [PSCustomObject]@{
    Environment = $Environment
    RanAt       = (Get-Date).ToString('o')
    Cases       = @($results | ForEach-Object {
        [PSCustomObject]@{
            Id                      = $_.Id
            VerdictMatch            = $_.VerdictMatch
            KeyFactsAllFound        = $_.KeyFactsAllFound
            SourceDocumentMentioned = $_.SourceDocumentMentioned
            NeedsHumanReview        = $_.NeedsHumanReview
            Error                   = $_.Error
        }
    })
}
$summary | ConvertTo-Json -Depth 8 | Set-Content -Path (Join-Path $reportDir 'summary.json') -Encoding utf8

# --- Diff vs the most recent previous local report --------------------
# Local-filesystem only: evaluation/reports/ is gitignored (real
# transcript content may be sensitive -- see evaluation/README.md), so
# this diff has nothing to compare against on a fresh checkout or a
# fresh CI runner. A pipeline that wants cross-run diffing must persist
# evaluation/reports/ as a build artifact between jobs itself.
$previousDir = Get-ChildItem -Path $OutputRoot -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -ne $reportTimestamp -and (Test-Path (Join-Path $_.FullName 'summary.json')) } |
    Sort-Object Name -Descending | Select-Object -First 1

Write-Host ""
if ($previousDir) {
    $previousSummary = Get-Content (Join-Path $previousDir.FullName 'summary.json') -Raw | ConvertFrom-Json
    $prevById = @{}
    foreach ($c in @($previousSummary.Cases)) { $prevById[$c.Id] = $c }
    $currById = @{}
    foreach ($c in $summary.Cases) { $currById[$c.Id] = $c }

    $diffLines = @()
    foreach ($id in ($currById.Keys | Sort-Object)) {
        $currPass = Get-KbEvalCasePassed -CaseResult $currById[$id]
        if ($prevById.ContainsKey($id)) {
            $prevPass = Get-KbEvalCasePassed -CaseResult $prevById[$id]
            if ($prevPass -and -not $currPass) { $diffLines += "REGRESSED: $id" }
            elseif (-not $prevPass -and $currPass) { $diffLines += "IMPROVED:  $id" }
        } else {
            $diffLines += "NEW CASE:  $id"
        }
    }
    foreach ($id in (@($prevById.Keys | Where-Object { -not $currById.ContainsKey($_) }) | Sort-Object)) {
        $diffLines += "REMOVED:   $id (present in $($previousDir.Name), absent this run)"
    }

    $diffBody = if ($diffLines.Count -eq 0) { "No change vs previous run.`n" } else { (($diffLines | ForEach-Object { "- $_" }) -join "`n") + "`n" }
    "# Diff vs previous run ($($previousDir.Name))`n`n$diffBody" | Set-Content -Path (Join-Path $reportDir 'diff-vs-previous.md') -Encoding utf8

    Write-Host "--- Diff vs previous run ($($previousDir.Name)) ---"
    if ($diffLines.Count -eq 0) { Write-Host "No change." } else { $diffLines | ForEach-Object { Write-Host $_ } }
} else {
    Write-Host "No previous report found under $OutputRoot -- this is the baseline run."
}

$needsReview = @($results | Where-Object { $_.NeedsHumanReview })
Write-Host ""
Write-Host "Report written to $reportDir"
Write-Host "$($needsReview.Count) of $($results.Count) case(s) flagged for human review (mechanical signal only -- see this script's docstring)."
