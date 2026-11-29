# Pester 3.4 syntax (inbox on Windows): Should Be / Should Throw.
# The page's own text in Edit (D-126): the read for the form (Get-PageEditText) and the save
# (Edit-Page with text / textWas), on the in-memory OneNote. Synthetic data only.
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent $here
$env:OBSIDINOTE_DATA_DIR = Join-Path $env:TEMP 'obsidinote-test-data'
foreach ($m in 'OneNote', 'PageMeta', 'NotebookStructure', 'Vault', 'WriterLease', 'Index', 'VaultSession', 'VaultStore', 'Linker', 'LinkCapture', 'Ingest') { Import-Module (Join-Path $root "lib\$m.psm1") -Force }
. (Join-Path $here 'FakeOneNote.ps1')
. (Join-Path $here 'SyntheticVault.ps1')

function Add-TextPage($W, [string]$Title, [string]$Text, [string]$Type = 'note', [string]$Bucket = 'Notes', [object[]]$Lines = $null) {
    $id = [string](& $W.store.NewId)
    $body = if ($Lines) { $Lines } else { ConvertTo-BodyLines $Text }
    $page = @{ id = $id; type = $Type; bucket = $Bucket; title = $Title; summary = 'S.'; topics = @('Security'); aliases = @(); links = @(); status = ''
        outlines = @(@{ role = 'body'; lines = $body }, @{ role = 'notes'; lines = @(@{ parts = @(@{ text = 'My own remark.'; href = '' }) }) }) }
    $cp = & $W.store.CreatePage -Page $page
    $page.pageId = [string]$cp.pageId; $page.link = [string]$cp.link; $page.section = [string]$cp.section
    $null = & $W.store.IndexAddPage -Page $page
    @{ id = $id; pageId = [string]$cp.pageId }
}

$bs = [string][char]92

Describe 'Edit: the text of a page the person typed' {
    $w = New-SyntheticVault
    $typed = "Instructions on how to run the deployment script:`n.${bs}Invoke-Thing.ps1 -TenantId '' -DeployFullPilot"
    $p = Add-TextPage $w 'Deploy notes' $typed
    $notesBefore = Get-FakeOutlineXml $w.f $p.pageId 'notes'
    $propsBefore = Get-FakeOutlineXml $w.f $p.pageId 'props'
    $read = Get-PageEditText -Store $w.store -Id $p.id

    It 'reads the page''s own text as Markdown, without "Your notes"' {
        $read.status | Should Be 'ok'
        $read.editable | Should Be $true
        $read.reason | Should Be ''
        $read.markdown | Should Be "Instructions on how to run the deployment script:`n`n.${bs}${bs}Invoke-Thing.ps1 -TenantId '' -DeployFullPilot"
        $read.markdown | Should Not Match 'My own remark'
    }
    $new = $read.markdown + "`n`nRun it from an **elevated** prompt."
    $r = Edit-Page -Store $w.store -Id $p.id -Changes @{ text = $new; textWas = $read.markdown }
    It 'saves a changed text into the body outline, and reads it back as typed' {
        $r.status | Should Be 'edited'
        ($r.changed -join ',') | Should Be 'text'
        (Get-PageEditText -Store $w.store -Id $p.id).markdown | Should Be $new
        Get-FakeOutlineXml $w.f $p.pageId 'body' | Should Match "font-weight:\s*bold[^>]*>elevated<"
    }
    It 'puts no empty line between two paragraphs on the page' {
        ([regex]::Matches((Get-FakeOutlineXml $w.f $p.pageId 'body'), '<one:OE[ >]')).Count | Should Be 3
    }
    It 'leaves "Your notes" and the properties as they were' {
        Get-FakeOutlineXml $w.f $p.pageId 'notes' | Should Be $notesBefore
        Get-FakeOutlineXml $w.f $p.pageId 'props' | Should Be $propsBefore
    }
    It 'puts no link on the words: a page named in the text is not linked by the save' {
        $r2 = Edit-Page -Store $w.store -Id $p.id -Changes @{ text = $new + "`n`nSee Zero-trust networking." }
        $r2.status | Should Be 'edited'
        Get-FakeOutlineXml $w.f $p.pageId 'body' | Should Not Match '<a '
    }
    It 'writes nothing when the text is as it was' {
        $before = $w.f.Writes.Count
        $now = (Get-PageEditText -Store $w.store -Id $p.id).markdown
        $same = Edit-Page -Store $w.store -Id $p.id -Changes @{ text = ($now -replace "`n", "`r`n") + "`r`n"; textWas = $now }
        $same.status | Should Be 'unchanged'
        $w.f.Writes.Count | Should Be $before
    }
    It 'refuses the save when the page''s text is no longer the one the form opened with' {
        $before = $w.f.Writes.Count
        $stale = Edit-Page -Store $w.store -Id $p.id -Changes @{ text = 'My new text.'; textWas = 'A text from before.' }
        $stale.status | Should Be 'invalid'
        $stale.message | Should Match 'changed in OneNote after you opened Edit'
        $w.f.Writes.Count | Should Be $before
    }
    It 'saves the text together with another field' {
        $now = (Get-PageEditText -Store $w.store -Id $p.id).markdown
        $both = Edit-Page -Store $w.store -Id $p.id -Changes @{ title = 'Deploy notes 2'; text = 'One line.'; textWas = $now }
        $both.status | Should Be 'edited'
        ($both.changed -join ',') | Should Be 'text,title'
        (Get-PageEditText -Store $w.store -Id $p.id).markdown | Should Be 'One line.'
        $w.open.model.pages[$p.id].title | Should Be 'Deploy notes 2'
    }
    It 'refuses a text over 60,000 characters' {
        $long = Edit-Page -Store $w.store -Id $p.id -Changes @{ text = ('a' * 60001) }
        $long.status | Should Be 'invalid'
        $long.message | Should Match '60,000'
    }
}

Describe 'Edit: links to pages in the text' {
    $w = New-SyntheticVault
    $l1 = [string]$w.open.model.pages['p1'].link
    if (-not $l1) { $l1 = $w.a.GetHyperlinkToObject([string]$w.open.model.pages['p1'].oneNoteId); $w.open.model.pages['p1'].link = $l1 }
    $p = Add-TextPage $w 'Linked note' '' -Lines @(@{ parts = @(@{ text = 'Read '; href = '' }, @{ text = 'the network rules'; href = $l1 }, @{ text = ' first.'; href = '' }) })
    $read = Get-PageEditText -Store $w.store -Id $p.id

    It 'shows a link to a page of the vault by its page id' {
        $read.markdown | Should Be 'Read [the network rules](obsn:p1) first.'
    }
    It 'keeps that link on a save, and takes a new one to another page' {
        $r = Edit-Page -Store $w.store -Id $p.id -Changes @{ text = $read.markdown + "`n`nThen [the plan](obsn:p3)."; textWas = $read.markdown }
        $r.status | Should Be 'edited'
        (Get-PageEditText -Store $w.store -Id $p.id).markdown | Should Be "Read [the network rules](obsn:p1) first.`n`nThen [the plan](obsn:p3)."
    }
    It 'refuses a link to a page that is not in the vault, and writes nothing' {
        $before = $w.f.Writes.Count
        $r = Edit-Page -Store $w.store -Id $p.id -Changes @{ text = 'See [nothing](obsn:p999).' }
        $r.status | Should Be 'invalid'
        $r.message | Should Match "page 'p999'"
        $w.f.Writes.Count | Should Be $before
    }
}

Describe 'Edit: a text that cannot be changed in the window' {
    $w = New-SyntheticVault

    It 'refuses the text ObsidiNote writes itself: a meeting, a Journal day, a link page' {
        foreach ($c in @(@{ type = 'meeting'; bucket = 'Meetings'; says = 'a meeting page' }, @{ type = 'log'; bucket = 'Journal/2026'; says = 'a Journal page' }, @{ type = 'link-web'; bucket = 'Web links'; says = 'a link page' })) {
            $p = Add-TextPage $w "Built $($c.type)" 'Text built from stored data.' -Type $c.type -Bucket $c.bucket
            $read = Get-PageEditText -Store $w.store -Id $p.id
            "$($read.editable)|$($read.markdown)" | Should Be 'False|'
            $read.reason | Should Match $c.says
            $before = $w.f.Writes.Count
            $r = Edit-Page -Store $w.store -Id $p.id -Changes @{ text = 'Changed.' }
            $r.status | Should Be 'invalid'
            $r.message | Should Match $c.says
            $w.f.Writes.Count | Should Be $before
        }
    }
    It 'refuses a text that holds a picture, and keeps the page as it is' {
        $p = Add-TextPage $w 'With a picture' 'A line above the picture.'
        $node = $w.f.Nodes[$p.pageId]
        $o = @($node.outlines | Where-Object { $_.xml -match 'obsn\.role" content="body"' })[0]
        $o.xml = $o.xml -replace '</one:OEChildren></one:Outline>$', '<one:OE><one:Image><one:Data>AAAA</one:Data></one:Image></one:OE></one:OEChildren></one:Outline>'
        $bodyBefore = Get-FakeOutlineXml $w.f $p.pageId 'body'
        $read = Get-PageEditText -Store $w.store -Id $p.id
        $read.editable | Should Be $false
        $read.reason | Should Match 'picture'
        (Edit-Page -Store $w.store -Id $p.id -Changes @{ text = 'Changed.' }).status | Should Be 'invalid'
        Get-FakeOutlineXml $w.f $p.pageId 'body' | Should Be $bodyBefore
    }
    It 'says not-found for a page that is not in the index' {
        (Get-PageEditText -Store $w.store -Id 'p999').status | Should Be 'not-found'
    }
    It 'refuses in a read-only session' {
        $p = Add-TextPage $w 'Read only' 'Text.'
        $w.box.lease = @{ mode = 'readonly'; sessionId = 'other'; holder = 'other'; expires = (Get-Date).AddMinutes(1); statePageId = ''; indexSectionId = '' }
        (Edit-Page -Store $w.store -Id $p.id -Changes @{ text = 'Changed.' }).status | Should Be 'refused'
    }
}
