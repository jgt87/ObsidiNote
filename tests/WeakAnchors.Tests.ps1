# Pester 3.4 syntax (inbox on Windows): Should Be / Should Throw.
# Words of a note become a link only for a core link (D-125): the rule in Add
# (lib/Linker.psm1 Test-LinkReply, lib/Ingest.psm1 Add-AnchorLinks) and the upgrade step weak-anchors
# that takes such links out of text written before (lib/Upgrade.psm1). Synthetic data only.
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $here
$env:OBSIDINOTE_DATA_DIR = Join-Path $env:TEMP 'obsidinote-test-data'
foreach ($m in 'OneNote', 'PageMeta', 'NotebookStructure', 'Vault', 'WriterLease', 'Index', 'VaultSession', 'VaultStore', 'Linker', 'LinkCapture', 'Ingest', 'Upgrade') { Import-Module (Join-Path $root "lib\$m.psm1") -Force }
. (Join-Path $here 'FakeOneNote.ps1')
. (Join-Path $here 'SyntheticVault.ps1')

function Get-TestPageLink($W, [string]$Id) {
    $p = $W.open.model.pages[$Id]
    if (-not $p.link) { $p.link = $W.a.GetHyperlinkToObject([string]$p.oneNoteId) }
    [string]$p.link
}

Describe 'Add: words of the item become a link only for a core link' {
    # The validator's half (the anchor of a link below core is emptied) is in tests/Linker.Tests.ps1.
    $text = 'A proxy checks who the user is before the partner portal opens, and replaces the old VPN.'
    It 'puts no link on the words for a link below core, whoever calls' {
        $lines = @(@{ parts = @(@{ text = $text; href = '' }); children = @() })
        $out = Add-AnchorLinks -Lines $lines -Links @(@{ anchor = 'partner portal'; link = 'onenote:#p2'; strength = 2 }, @{ anchor = 'checks who the user is'; link = 'onenote:#p1'; strength = 3 })
        (@(@($out)[0]['parts'] | Where-Object { $_['href'] } | ForEach-Object { "$($_['text'])>$($_['href'])" }) -join '|') | Should Be 'checks who the user is>onenote:#p1'
    }
    It 'says 3 is the lowest strength that links words' {
        Get-AnchorStrength | Should Be 3
    }
}

Describe 'Upgrade weak-anchors: links on words to pages below core, written before 2026-11-29' {
    $w = New-SyntheticVault
    $l1 = Get-TestPageLink $w 'p1'; $l2 = Get-TestPageLink $w 'p2'; $l3 = Get-TestPageLink $w 'p3'
    $id = [string](& $w.store.NewId)
    $line = @{ parts = @(
            @{ text = 'The proxy '; href = '' }, @{ text = 'checks who the user is'; href = $l1 },
            @{ text = '. Run the '; href = '' }, @{ text = 'environment deployment script'; href = $l3 },
            @{ text = ' after '; href = '' }, @{ text = 'Partner portal: access review notes'; href = $l2 },
            @{ text = ', also '; href = '' }, @{ text = $l2; href = $l2 }, @{ text = '.'; href = '' }) }
    $page = @{ id = $id; type = 'note'; bucket = 'Notes'; title = 'Deploy notes'; summary = 'How to deploy.'; topics = @('Security'); aliases = @(); status = ''
        links = @(@{ target = 'p1'; strength = 3; why = 'core' }, @{ target = 'p3'; strength = 2; why = 'related' }, @{ target = 'p2'; strength = 1; why = 'loose' })
        outlines = @(@{ role = 'body'; lines = @($line) }, @{ role = 'notes'; lines = @(@{ parts = @(@{ text = 'my own words'; href = $l3 }) }) }) }
    $cp = & $w.store.CreatePage -Page $page
    $page.pageId = [string]$cp.pageId; $page.link = [string]$cp.link; $page.section = [string]$cp.section
    $null = & $w.store.IndexAddPage -Page $page
    $newMark = [string]$w.open.model.pages[$id]['anchorRule']
    # Old-shaped: a page of an earlier version has no mark.
    $w.open.model.pages[$id].anchorRule = ''
    $notesBefore = Get-FakeOutlineXml $w.f $page.pageId 'notes'
    $metaBefore = [string](Get-FakeMeta $w.f $page.pageId)['obsn.links']
    $updatedBefore = [string]$w.open.model.pages['p1'].updated

    It 'marks a page that Add files today as following the rule' {
        $newMark | Should Be '3'
    }
    It 'plans a read of the pages with a link below core, and only a mark for the others' {
        (@(Get-UpgradePlan -Model $w.open.model | Where-Object { $_.step -eq 'weak-anchors' } | ForEach-Object { "$($_.id):$($_.type)" } | Sort-Object) -join ',') | Should Be (@("p1:mark", "p2:mark", "p3:check", "${id}:check" | Sort-Object) -join ',')
    }
    $r = Invoke-VaultUpgrade -Store $w.store
    $body = Get-FakeOutlineXml $w.f $page.pageId 'body'
    It 'takes the link off the words for the page below core, keeps the words, and says so' {
        $r.status | Should Be 'done'
        $r.unlinked | Should Be 1
        $body | Should Match 'Run the environment deployment script after'
        $body | Should Not Match '>environment deployment script</a>'
        (Format-UpgradeStatus $r).detail | Should Be 'links to loosely related pages taken off the words of 1 page(s); the pages stay in their link lists'
    }
    It 'keeps the core link, a link whose text is the page''s title, and a pasted address' {
        $body | Should Match '>checks who the user is</a>'
        $body | Should Match '>Partner portal: access review notes</a>'
        ([regex]::Matches($body, '<a ')).Count | Should Be 3
    }
    It 'leaves "Your notes" and the page''s link list as they were' {
        Get-FakeOutlineXml $w.f $page.pageId 'notes' | Should Be $notesBefore
        [string](Get-FakeMeta $w.f $page.pageId)['obsn.links'] | Should Be $metaBefore
        @($w.open.model.pages[$id].links).Count | Should Be 3
    }
    It 'marks every page checked, without a new change date' {
        (@('p1', 'p2', 'p3', $id | ForEach-Object { [string]$w.open.model.pages[$_]['anchorRule'] }) -join '') | Should Be '3333'
        [string]$w.open.model.pages['p1'].updated | Should Be $updatedBefore
    }
    It 'keeps the mark in the index entry' {
        # Through the JSON the Index page holds, as a start reads it.
        $entries = ConvertFrom-Json (ConvertTo-CompactJson -Value @(ConvertTo-IndexEntry $w.open.model.pages[$id]))
        (ConvertFrom-IndexEntry @($entries)[0])['anchorRule'] | Should Be '3'
    }
    It 'reads and writes nothing at the next start' {
        $before = $w.f.Writes.Count
        $again = Invoke-VaultUpgrade -Store $w.store
        @(Get-UpgradePlan -Model $w.open.model | Where-Object { $_.step -eq 'weak-anchors' }).Count | Should Be 0
        $again.unlinked | Should Be 0
        Format-UpgradeStatus $again | Should Be $null
        $w.f.Writes.Count | Should Be $before
    }
}

Describe 'Upgrade weak-anchors: what it never touches' {
    $w = New-SyntheticVault
    $l2 = Get-TestPageLink $w 'p2'
    $id = [string](& $w.store.NewId)
    # A series page: its day links are ObsidiNote's own, to pages it links to with strength 1.
    $page = @{ id = $id; type = 'meeting'; kind = 'series'; series = 'Tidal beds'; bucket = 'Meetings'; title = 'Tidal beds (series)'; summary = 'A series.'; topics = @('Projects'); aliases = @(); status = ''
        links = @(@{ target = 'p2'; strength = 1; why = 'A meeting of this series.' })
        outlines = @(@{ role = 'body'; lines = @(@{ parts = @(@{ text = 'Latest meeting: '; href = '' }, @{ text = '2026-11-20'; href = $l2 }) }) }) }
    $cp = & $w.store.CreatePage -Page $page
    $page.pageId = [string]$cp.pageId; $page.link = [string]$cp.link; $page.section = [string]$cp.section
    $null = & $w.store.IndexAddPage -Page $page
    $w.open.model.pages[$id].anchorRule = ''
    $bodyBefore = Get-FakeOutlineXml $w.f $page.pageId 'body'

    It 'only marks a series page' {
        (@(Get-UpgradePlan -Model $w.open.model | Where-Object { $_.step -eq 'weak-anchors' -and $_.id -eq $id } | ForEach-Object { $_.type }) -join ',') | Should Be 'mark'
        $r = Invoke-VaultUpgrade -Store $w.store
        $r.unlinked | Should Be 0
        Get-FakeOutlineXml $w.f $page.pageId 'body' | Should Be $bodyBefore
        [string]$w.open.model.pages[$id]['anchorRule'] | Should Be '3'
    }
    It 'stays quiet and marks nothing in a read-only session' {
        $w2 = New-SyntheticVault
        $w2.box.lease = @{ mode = 'readonly'; sessionId = 'other'; holder = 'other'; expires = (Get-Date).AddMinutes(1); statePageId = ''; indexSectionId = '' }
        $before = $w2.f.Writes.Count
        Format-UpgradeStatus (Invoke-VaultUpgrade -Store $w2.store) | Should Be $null
        $w2.f.Writes.Count | Should Be $before
        [string]$w2.open.model.pages['p3']['anchorRule'] | Should Be ''
    }
}
