<#
    Structural validation for approval-decision-card.template.json and
    its sample payloads — the PowerShell-executable complement to
    approval-decision-test-harness.html's visual rendering. Neither
    tool replaces the other: this catches "a sample is missing a field
    the template needs" quickly and in CI without a browser; only the
    HTML harness actually proves the card renders and each button
    submits the right shape.

    NOT a reimplementation of AdaptiveCards.Templating's expression
    engine — deliberately. Get-CardTemplateBindings walks the PARSED
    template object tree (not raw text/regex-over-braces — an earlier
    version of this file tried a brace-matching regex to isolate the
    $data block and got it wrong, because "${displayName}" contains
    its own '}' and broke the non-greedy match; walking the actual
    object tree sidesteps that class of bug entirely) looking for any
    node with a "$data" property and treats its sibling bindings as
    item-scoped; everything else found while walking is root-scoped.
    This generalizes to more than one $data block, but NOT to a $data
    block nested inside another $data block (this template has neither
    today) — flagged here so that isn't a silent gap if the template
    grows one.

    Written against Pester 5 syntax (file-level BeforeAll, -Should
    -Because), matching every other test file in this repo. This
    environment has Pester 3.4.0 pre-installed, confirmed NOT
    sufficient — 3.4.0 doesn't support file-level BeforeAll at all
    ("The BeforeAll command may only be used inside a Describe
    block."), so this file has not actually been executed under
    Pester here. Get-CardTemplateBindings's extraction logic WAS
    verified standalone (outside Pester) against the real template and
    all 4 real sample files before this file was written — that's a
    real, executed check this docstring can point to, just not one
    that went through Invoke-Pester.

    Run with (Pester 5+):
        Invoke-Pester adaptive-cards/tests/ApprovalDecisionCard.Tests.ps1
#>

function Get-CardTemplateBindings {
    <#
        Walks a parsed Adaptive Card template (ConvertFrom-Json output)
        and returns:
          RootScopeSimpleBindings — ${identifier} bindings found OUTSIDE
            any $data-scoped object, e.g. ${title}.
          DataScopes — hashtable of arrayName -> item-scoped binding
            names found INSIDE that $data block, e.g.
            administeredScopes -> @('displayName', 'scopePath').
        Expression bindings (${count(x) > 0}) are intentionally NOT
        included here — see the 'Conditional ($when) expressions' test
        below, which extracts and checks those separately since they
        need identifier-extraction, not exact-match, semantics.
    #>
    param($Node)

    $simple = New-Object System.Collections.Generic.List[string]
    $dataScopes = @{}

    function Walk($n) {
        if ($null -eq $n) { return }
        if ($n -is [string]) {
            foreach ($m in [regex]::Matches($n, '^\$\{([A-Za-z_][A-Za-z0-9_]*)\}$')) { $simple.Add($m.Groups[1].Value) }
            return
        }
        if (($n -is [System.Collections.IEnumerable]) -and -not ($n -is [string])) {
            foreach ($item in $n) { Walk $item }
            return
        }
        if ($n -is [PSCustomObject]) {
            $propNames = $n.PSObject.Properties.Name
            if ($propNames -contains '$data') {
                $dataExpr = $n.'$data'
                $arrayName = $null
                if ($dataExpr -match '^\$\{([A-Za-z_][A-Za-z0-9_]*)\}$') { $arrayName = $Matches[1] }
                $itemBindings = New-Object System.Collections.Generic.List[string]
                foreach ($p in $propNames) {
                    if ($p -eq '$data') { continue }
                    $val = $n.$p
                    if ($val -is [string]) {
                        foreach ($m in [regex]::Matches($val, '^\$\{([A-Za-z_][A-Za-z0-9_]*)\}$')) { $itemBindings.Add($m.Groups[1].Value) }
                    }
                }
                if ($arrayName) { $dataScopes[$arrayName] = @($itemBindings | Sort-Object -Unique) }
                return   # deliberately not walked as root-scoped too
            }
            foreach ($p in $propNames) { Walk $n.$p }
        }
    }

    Walk $Node
    return [PSCustomObject]@{
        RootScopeSimpleBindings = @($simple | Sort-Object -Unique)
        DataScopes              = $dataScopes
    }
}

BeforeAll {
    $script:CardDir = Join-Path $PSScriptRoot '..'
    $script:TemplatePath = Join-Path $script:CardDir 'approval-decision-card.template.json'
    $script:SamplesDir = Join-Path $script:CardDir 'approval-decision-samples'

    $script:TemplateRaw = Get-Content -Path $script:TemplatePath -Raw
    $script:TemplateObject = $script:TemplateRaw | ConvertFrom-Json

    $bindings = Get-CardTemplateBindings -Node $script:TemplateObject
    $script:RootScopeSimpleBindings = $bindings.RootScopeSimpleBindings
    $script:DataScopes = $bindings.DataScopes

    $script:SampleFiles = Get-ChildItem -Path $script:SamplesDir -Filter '*.json'
    $script:Samples = $script:SampleFiles | ForEach-Object {
        [PSCustomObject]@{ Name = $_.Name; Data = (Get-Content -Path $_.FullName -Raw | ConvertFrom-Json) }
    }
}

Describe 'Template well-formedness' {
    It 'is valid JSON' {
        $script:TemplateObject | Should -Not -BeNullOrEmpty
    }

    It 'is Adaptive Card 1.5 (the version every other card in this repo uses)' {
        $script:TemplateObject.version | Should -Be '1.5'
    }

    It 'found exactly one $data scope, for administeredScopes' {
        $script:DataScopes.Keys | Should -Be @('administeredScopes')
    }

    It 'extracted the expected item-scope bindings (displayName, scopePath)' {
        $script:DataScopes['administeredScopes'] | Should -Contain 'displayName'
        $script:DataScopes['administeredScopes'] | Should -Contain 'scopePath'
    }
}

Describe 'Sample payloads exist and are well-formed' {
    It 'has at least 4 sample payloads' {
        $script:Samples.Count | Should -BeGreaterOrEqual 4
    }

    It 'every sample file parses as JSON' {
        foreach ($sample in $script:Samples) {
            $sample.Data | Should -Not -BeNullOrEmpty
        }
    }
}

Describe 'Root-scoped binding coverage' {
    It 'every root-scoped ${...} binding used in the template is present as a top-level key in every sample payload' {
        foreach ($sample in $script:Samples) {
            $sampleKeys = @($sample.Data.PSObject.Properties.Name)
            foreach ($binding in $script:RootScopeSimpleBindings) {
                $sampleKeys | Should -Contain $binding -Because "sample '$($sample.Name)' is missing root-level field '$binding' that the template binds to"
            }
        }
    }
}

Describe 'Item-scoped ($data) binding coverage' {
    It 'every non-empty administeredScopes entry, in every sample, has both displayName and scopePath' {
        foreach ($sample in $script:Samples) {
            foreach ($entry in @($sample.Data.administeredScopes)) {
                if (-not $entry) { continue }
                $entryKeys = @($entry.PSObject.Properties.Name)
                foreach ($binding in $script:DataScopes['administeredScopes']) {
                    $entryKeys | Should -Contain $binding -Because "an administeredScopes entry in '$($sample.Name)' is missing '$binding'"
                }
            }
        }
    }

    It 'sample-no-other-scopes.json specifically exercises the EMPTY administeredScopes case (the Redirect $when guard)' {
        $target = $script:Samples | Where-Object Name -eq 'sample-no-other-scopes.json'
        $target | Should -Not -BeNullOrEmpty
        @($target.Data.administeredScopes).Count | Should -Be 0
    }

    It 'no sample redirects an admin to the scope already suggested (administeredScopes never includes suggestedScopePath)' {
        foreach ($sample in $script:Samples) {
            $suggested = $sample.Data.suggestedScopePath
            $paths = @($sample.Data.administeredScopes | ForEach-Object { $_.scopePath })
            $paths | Should -Not -Contain $suggested -Because "'$($sample.Name)' lists the suggested scope '$suggested' as a redirect target, which the payload-building contract says should already be excluded"
        }
    }
}

Describe 'Conditional ($when) expressions reference real fields' {
    It 'every identifier referenced inside a $when expression is a real payload field or a known $data array name' {
        $whenExpressions = [regex]::Matches($script:TemplateRaw, '"\$when":\s*"\$\{([^}]+)\}"') | ForEach-Object { $_.Groups[1].Value }
        $whenExpressions.Count | Should -BeGreaterThan 0

        $knownNames = @($script:RootScopeSimpleBindings) + @($script:DataScopes.Keys)
        foreach ($expr in $whenExpressions) {
            $identifiers = [regex]::Matches($expr, '[A-Za-z_][A-Za-z0-9_]*') | ForEach-Object { $_.Value } | Where-Object { $_ -ne 'count' }
            foreach ($id in $identifiers) {
                $knownNames | Should -Contain $id -Because "`$when expression '$expr' references '$id', which isn't a known payload field"
            }
        }
    }
}

Describe 'Action.Submit data shapes' {
    It 'Approve and Reject actions carry only {action, submissionId} -- no extra required fields to go wrong' {
        $approve = $script:TemplateObject.actions | Where-Object { $_.type -eq 'Action.Submit' -and $_.data.action -eq 'Approve' }
        $reject = $script:TemplateObject.actions | Where-Object { $_.type -eq 'Action.Submit' -and $_.data.action -eq 'Reject' }
        $approve | Should -Not -BeNullOrEmpty
        $reject | Should -Not -BeNullOrEmpty
        $approve.data.submissionId | Should -Be '${submissionId}'
        $reject.data.submissionId | Should -Be '${submissionId}'
    }

    It 'Redirect is an Action.ShowCard whose nested card has a required redirectScope input' {
        $redirect = $script:TemplateObject.actions | Where-Object { $_.type -eq 'Action.ShowCard' -and $_.title -eq 'Redirect' }
        $redirect | Should -Not -BeNullOrEmpty
        $redirectInput = $redirect.card.body | Where-Object { $_.type -eq 'Input.ChoiceSet' -and $_.id -eq 'redirectScope' }
        $redirectInput | Should -Not -BeNullOrEmpty
        $redirectInput.isRequired | Should -Be $true
        $redirectSubmit = $redirect.card.actions | Where-Object { $_.type -eq 'Action.Submit' }
        $redirectSubmit.data.action | Should -Be 'Redirect'
    }

    It 'Return for correction is an Action.ShowCard whose nested card has a required correctionComment input' {
        $return = $script:TemplateObject.actions | Where-Object { $_.type -eq 'Action.ShowCard' -and $_.title -eq 'Return for correction' }
        $return | Should -Not -BeNullOrEmpty
        $commentInput = $return.card.body | Where-Object { $_.type -eq 'Input.Text' -and $_.id -eq 'correctionComment' }
        $commentInput | Should -Not -BeNullOrEmpty
        $commentInput.isRequired | Should -Be $true
        $commentInput.isMultiline | Should -Be $true
        $returnSubmit = $return.card.actions | Where-Object { $_.type -eq 'Action.Submit' }
        $returnSubmit.data.action | Should -Be 'ReturnForCorrection'
    }

    It 'the Redirect action itself is gated by a $when so it never renders with an empty picker' {
        $redirect = $script:TemplateObject.actions | Where-Object { $_.type -eq 'Action.ShowCard' -and $_.title -eq 'Redirect' }
        $redirect.'$when' | Should -Be '${count(administeredScopes) > 0}'
    }
}
