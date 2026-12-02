# pr-merge-gate.Tests.ps1 -- Pester 3.4.0 (Issue #394)
#
# Cubre G1-G33b del Issue #394 (gate de metodo de merge para PRs de release). Dot-sourcea el
# hook para invocar Test-PrMergeGate / Invoke-PrMergeGateEntry in-process y mockear
# Resolve-PrForGate / Get-OriginRepoSlug / Invoke-GhWithTimeout. Solo ASCII.

. (Join-Path $PSScriptRoot 'shell-quoting.ps1')
. (Join-Path $PSScriptRoot 'gh-pr-parse.ps1')

Describe 'G31 - Get-MergeTarget con flags cortos que llevan valor' {

    It 'G31: -R o/r 12 --squash resuelve 12, no el valor del flag' {
        Get-MergeTarget -Segment 'gh pr merge -R o/r 12 --squash' | Should Be '12'
    }

    It 'G31: -t con valor antes del target' {
        Get-MergeTarget -Segment 'gh pr merge -t "titulo largo" 12 --squash' | Should Be '12'
    }

    It 'G31: -b con valor antes del target' {
        Get-MergeTarget -Segment 'gh pr merge -b cuerpo 12 --merge' | Should Be '12'
    }

    It 'G31: -F con valor antes del target' {
        Get-MergeTarget -Segment 'gh pr merge -F notas.txt 12 --merge' | Should Be '12'
    }

    It 'G31: --repo largo sigue funcionando' {
        Get-MergeTarget -Segment 'gh pr merge --repo o/r 12 --squash' | Should Be '12'
    }

    It 'condicion 1 del challenger: -r (rebase) antes del target no consume el target' {
        Get-MergeTarget -Segment 'gh pr merge -r 12' | Should Be '12'
    }

    It 'condicion 1 del challenger: -s (squash) antes del target no consume el target' {
        Get-MergeTarget -Segment 'gh pr merge -s 12' | Should Be '12'
    }

    It 'flags cortos agrupados (-ds) no consumen el target' {
        Get-MergeTarget -Segment 'gh pr merge -ds 12' | Should Be '12'
    }

    It 'sin target explicito devuelve null' {
        Get-MergeTarget -Segment 'gh pr merge --squash' | Should Be $null
    }
}
