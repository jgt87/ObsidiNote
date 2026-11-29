# Ingest: Add (capture anything into the active vault). FEASIBILITY.md sections 4 and 5.
# Invoke-AddRequest  text or link -> Intake page (01 Intake, status new, with the request reference)
#                    -> Copilot -> validate -> content page in its bucket (properties + obsn Meta +
#                    body with onenote: links) -> "Linked from" on target pages -> index -> Intake item
#                    filed (or failed + reason). When Copilot is still answering at the end of the wait
#                    (the bridge's 'Pending', it is never stopped) the item becomes 'waiting' with the
#                    reference and the chat's address, and nothing else is written.
# Receive-AddAnswer  "Check for the answer": reads that chat, takes ONLY the answer whose "ref" is the
#                    item's reference (and, for a link, whose "source" is the item's link) and runs the
#                    same pipeline from it (Invoke-AddRequest -Resume); anything else writes nothing.
# Undo-AddRequest    removes the created page (to OneNote's Deleted Pages) and reverts backlinks.
# Code names (CreateInboxItem, inbox fields) keep the section's old name "Inbox"; people see "Intake".
# Update-LinkSummary re-reads a link page's source: old vs new, last 3 summaries, never "Your
#                    notes", asks before replacing a hand-edited summary.
# Every read and write goes through the injected $Store adapter (see Get-IngestStoreContract);
# the adapter's write guard keeps writes inside the active vault. Copilot is the injected $Ask
# scriptblock (prompt -> reply text, or the bridge's reply object). Nothing is written to disk
# here; the log gets ids, counts and timings only. Results are JSON-ready ordered hashtables.
# PS 5.1, ASCII only.
Set-StrictMode -Version 2.0
Import-Module (Join-Path $PSScriptRoot 'Linker.psm1')
Import-Module (Join-Path $PSScriptRoot 'LinkCapture.psm1')
Import-Module (Join-Path $PSScriptRoot 'MarkdownLines.psm1')
Import-Module (Join-Path $PSScriptRoot 'NotebookStructure.psm1')
Import-Module (Join-Path $PSScriptRoot 'Log.psm1')
Import-Module (Join-Path $PSScriptRoot 'PageMeta.psm1')   # ConvertTo-TagList: the one tag normal form
Import-Module (Join-Path $PSScriptRoot 'Journal.psm1')    # one journal page per day (2026-11-17)
Import-Module (Join-Path $PSScriptRoot 'Meetings.psm1')   # a meeting's series and page title (2026-11-18)

$script:StoreContract = @(
    'AssertWritable', 'VaultName', 'GetIndex', 'TypeList', 'BucketForType', 'LinkBucket', 'NormalizeUrl',
    'FindPageByUrl', 'NewId', 'CreateInboxItem', 'SetInboxStatus', 'SetInboxWaiting', 'ReadInboxItem', 'CreatePage', 'ReadPage', 'UpdatePage',
    'SetLinkedFrom', 'DeletePage', 'IndexAddPage', 'IndexUpdatePage', 'IndexRemovePage', 'RewriteBodyLinks'
)

function New-RequestRef {
    <# A short reference code for one Copilot request: 'r' + 8 random base36 characters. It holds no
       content; it ties an answer in the chat to the Intake item that asked for it. #>
    $d = '0123456789abcdefghijklmnopqrstuvwxyz'
    $bytes = New-Object byte[] 8
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    'r' + (-join @($bytes | ForEach-Object { $d[[int]$_ % 36] }))
}

function Get-IngestStoreContract { , @($script:StoreContract) }

function Get-MissingStoreFunctions {
    <# The contract names the adapter lacks (empty = complete). #>
    param([Parameter(Mandatory)]$Store)
    , @($script:StoreContract | Where-Object { -not ((Get-LkProp $Store $_ $null) -is [scriptblock]) })
}

function Invoke-Store {
    param([Parameter(Mandatory)]$Store, [Parameter(Mandatory)][string]$Name, [hashtable]$Arguments = @{})
    $f = Get-LkProp $Store $Name $null
    if (-not ($f -is [scriptblock])) { throw "The store adapter has no '$Name'." }
    & $f @Arguments
}

function Get-IngestNow {
    param([hashtable]$Options)
    if ($Options -and $Options.ContainsKey('Now') -and $Options['Now']) { return [datetime]$Options['Now'] }
    Get-Date
}

function Get-IngestOption {
    param([hashtable]$Options, [string]$Name, $Default)
    if ($Options -and $Options.ContainsKey($Name) -and $null -ne $Options[$Name]) { return $Options[$Name] }
    $Default
}

function Invoke-IngestAsk {
    <# Calls Copilot. Returns @{ ok; text; error; ms }. $Ask may return a string or the bridge's
       reply object (Text + Result); a Result other than Success is a failure. Never throws. #>
    param([Parameter(Mandatory)][scriptblock]$Ask, [Parameter(Mandatory)][string]$Prompt)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { $r = & $Ask $Prompt } catch {
        return @{ ok = $false; text = ''; error = "Copilot did not answer: $($_.Exception.Message)"; ms = [int]$sw.ElapsedMilliseconds }
    }
    $ms = [int]$sw.ElapsedMilliseconds
    if ($r -is [array]) { $r = ($r | ForEach-Object { [string]$_ }) -join "`n" }
    if ($null -eq $r) { return @{ ok = $false; text = ''; error = 'Copilot gave no answer.'; ms = $ms } }
    if ($r -is [string]) { return @{ ok = $true; text = $r; error = ''; ms = $ms } }
    $res = [string](Get-LkProp $r 'Result' 'Success')
    # Pending: Copilot was still answering when the wait ended and was left running (never stopped).
    if ($res -eq 'Pending') { return @{ ok = $false; pending = $true; chatUrl = [string](Get-LkProp $r 'ChatUrl' ''); text = ''; error = 'Copilot did not answer in time; it is still working on it.'; ms = $ms } }
    if ($res -eq 'Busy') { return @{ ok = $false; text = ''; error = 'Copilot is still answering an earlier item, so nothing was sent. Try again in a minute.'; ms = $ms } }
    if ($res -and $res -ne 'Success') { return @{ ok = $false; text = ''; error = "Copilot gave no answer ($res)."; ms = $ms } }
    if (Get-LkProp $r 'Cancelled' $false) { return @{ ok = $false; text = ''; error = 'The request was cancelled.'; ms = $ms } }
    @{ ok = $true; text = [string](Get-LkProp $r 'Text' ''); error = ''; ms = $ms }
}

function New-AddResult {
    param([string]$Status, [string]$Kind, [string]$Message = '')
    [ordered]@{
        # added | failed | updated | unchanged | kept | needs-confirmation | could-not-update | ask-instead
        # | waiting (Copilot still answering; the item waits in the Intake) | still-waiting | mismatch
        # | invalid | refused (the outcomes of "Check for the answer", Receive-AddAnswer)
        status    = $Status
        kind      = $Kind          # text | link
        message   = $Message
        inboxId   = ''             # the Intake item's page id (waiting and the check's outcomes)
        ref       = ''             # its request reference
        text      = ''
        page      = $null
        chips     = @()
        links     = @()
        backlinks = 0
        related   = @()
        dropped   = @()
        warnings  = @()
        timings   = [ordered]@{ totalMs = 0; inboxMs = 0; copilotMs = 0; writeMs = 0; indexMs = 0 }
        undo      = $null
        inbox     = $null
        update    = $null
        confirm   = $null
    }
}

function Get-InboxTitle {
    param([string]$Text)
    $first = @($Text -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -First 1)
    $t = if ($first.Count) { ($first[0] -replace '\s+', ' ').Trim() } else { 'Item' }
    if ($t.Length -gt 80) { $t = $t.Substring(0, 77).TrimEnd() + '...' }
    $t
}

function Get-UrlHostName {
    param([string]$Url)
    $m = [regex]::Match($Url, '^(?i)https?://(?:[^/?#@]*@)?([^/?#:]+)')
    if ($m.Success) { return $m.Groups[1].Value.ToLowerInvariant() }
    ''
}

function Add-AnchorLinks {
    <# Turns the first occurrence of each link's anchor in $Lines (line model, children included)
       into a link part to the target page. Links without an anchor or a target link are skipped,
       and so is a link rated below core (Get-AnchorStrength; Test-LinkReply already empties those
       anchors, this holds for any other caller). Returns the new line list. #>
    param([object[]]$Lines = @(), [object[]]$Links = @())
    $todo = New-Object System.Collections.Generic.List[object]
    $min = Get-AnchorStrength
    foreach ($l in @($Links)) {
        if (-not $l -or -not $l['anchor'] -or -not $l['link']) { continue }
        if ($l.ContainsKey('strength') -and [int]$l['strength'] -lt $min) { continue }
        $todo.Add($l)
    }
    if (-not $todo.Count) { return , @($Lines) }
    $state = @{ todo = $todo }
    , @(foreach ($line in @($Lines)) { Add-AnchorLinksToLine -Line $line -State $state })
}

function Add-AnchorLinksToLine {
    param($Line, $State)
    if ($null -eq $Line) { return }
    $parts = @($Line['parts'])
    foreach ($l in @($State.todo.ToArray())) {
        $p = ($l['anchor'] -replace '\s+', ' ').Trim()
        $pat = '(?<![\p{L}\p{N}])' + ([regex]::Escape($p) -replace '\\ ', '\s+') + '(?![\p{L}\p{N}])'
        $new = @(); $hit = $false
        foreach ($part in $parts) {
            # Never inside a link or inline code; a code line (fenced block) is left alone too.
            if ($hit -or $part['href'] -or $part['code'] -or $Line['code']) { $new += $part; continue }
            $m = [regex]::Match([string]$part['text'], $pat, 'IgnoreCase')
            if (-not $m.Success) { $new += $part; continue }
            $s = [string]$part['text']
            # The pieces keep the part's bold/italic/strike (Markdown), only the text and href change.
            if ($m.Index -gt 0) { $new += (Copy-PartWith $part $s.Substring(0, $m.Index) '') }
            $new += (Copy-PartWith $part $m.Value ([string]$l['link']))
            $rest = $s.Substring($m.Index + $m.Length)
            if ($rest) { $new += (Copy-PartWith $part $rest '') }
            $hit = $true
        }
        $parts = $new
        if ($hit) { [void]$State.todo.Remove($l) }
    }
    $kids = @(foreach ($c in @($Line['children'])) { Add-AnchorLinksToLine -Line $c -State $State })
    # Every other field of the line (list, heading, quote, code, table) is kept as it was.
    $out = @{}
    foreach ($k in @($Line.Keys)) { $out[$k] = $Line[$k] }
    $out['parts'] = $parts; $out['bold'] = [bool]$Line['bold']; $out['collapsed'] = [bool]$Line['collapsed']; $out['children'] = $kids
    $out
}

function Copy-PartWith($Part, [string]$Text, [string]$Href) {
    $p = @{}
    foreach ($k in @($Part.Keys)) { $p[$k] = $Part[$k] }
    $p['text'] = $Text; $p['href'] = $Href
    $p
}

function ConvertTo-BodyLines {
    <# The item's text as outline lines. Markdown (headings, lists, emphasis, links, code, tables;
       lib/MarkdownLines.psm1) becomes real OneNote formatting (D-116); other text stays one
       plain line per text line. Trailing empty lines are dropped. #>
    param([string]$Text)
    if (Test-MarkdownText $Text) { return , @(ConvertFrom-MarkdownText $Text) }
    $raw = @($Text -split '\r?\n')
    $end = $raw.Count - 1
    while ($end -ge 0 -and -not $raw[$end].Trim()) { $end-- }
    if ($end -lt 0) { return , @() }
    , @(foreach ($t in $raw[0..$end]) { New-LinkLine -Text $t.TrimEnd() })
}

function Get-IndexPageMap {
    param($Index)
    $m = @{}
    foreach ($p in @(Get-LkProp $Index 'pages' @())) {
        $id = [string](Get-LkProp $p 'id' '')
        if ($id) { $m[$id] = $p }
    }
    $m
}

function Get-IncomingSources {
    <# The pages that link to $TargetId: index edges plus the links on the page records (the page
       wins), without $ExcludeId, plus $Add. Returns @(@{ id; title; link }) sorted by title. #>
    param($Index, [string]$TargetId, [string]$ExcludeId = '', $Add = $null)
    $pages = Get-IndexPageMap $Index
    $from = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($e in @(Get-LkProp $Index 'edges' @())) {
        if ([string](Get-LkProp $e 'to' '') -eq $TargetId) { [void]$from.Add([string](Get-LkProp $e 'from' '')) }
    }
    foreach ($p in $pages.Values) {
        foreach ($l in @(Get-LkProp $p 'links' @())) {
            $t = [string](Get-LkProp $l 'target' (Get-LkProp $l 't' ''))
            if ($t -eq $TargetId) { [void]$from.Add([string](Get-LkProp $p 'id' '')) }
        }
    }
    $out = @(foreach ($f in $from) {
        if (-not $f -or $f -eq $ExcludeId -or -not $pages.ContainsKey($f)) { continue }
        @{ id = $f; title = [string](Get-LkProp $pages[$f] 'title' ''); link = [string](Get-LkProp $pages[$f] 'link' '') }
    })
    if ($Add -and -not $from.Contains([string]$Add['id'])) { $out += $Add }
    , @($out | Sort-Object { [string]$_['title'] })
}

function Update-Backlinks {
    <# Rewrites the "Linked from" outline of each target. Returns @{ count; warnings }. #>
    param($Store, $Index, [string[]]$Targets = @(), [string]$ExcludeId = '', $Add = $null)
    $count = 0; $warn = @()
    foreach ($t in @($Targets | Where-Object { $_ } | Select-Object -Unique)) {
        $src = Get-IncomingSources -Index $Index -TargetId $t -ExcludeId $ExcludeId -Add $Add
        try { Invoke-Store $Store 'SetLinkedFrom' @{ Id = $t; Sources = $src } | Out-Null; $count++ }
        catch { $warn += "The ""Linked from"" list of page $t could not be updated: $($_.Exception.Message)" }
    }
    @{ count = $count; warnings = $warn }
}

function Get-PageView {
    <# The "Placed in the central index" data of the Add result. #>
    param([hashtable]$Page, [string]$Vault)
    $paths = @($Page['topics'] | Where-Object { $_ })
    $sec = [string]$Page['section']
    if (-not $sec) { $sec = [string]$Page['bucket'] }
    $one = @($Vault) + @($sec.Split('/') | Where-Object { $_ }) + @([string]$Page['title'])
    [ordered]@{
        id          = $Page['id']
        title       = $Page['title']
        type        = $Page['type']
        bucket      = $Page['bucket']
        section     = $sec
        link        = [string]$Page['link']
        url         = [string]$Page['url']
        topicPath   = $(if ($paths.Count) { [string]$paths[0] } else { '' })
        alsoUnder   = @($paths | Select-Object -Skip 1)
        oneNotePath = @($one | Where-Object { $_ })
        unfiled     = ($paths.Count -eq 0)
    }
}

function Get-Chips {
    param([string]$Type, [object[]]$Aliases = @(), [object[]]$Topics = @())
    $c = @(@{ kind = 'type'; label = $Type })
    foreach ($a in @($Aliases | Where-Object { $_ })) { $c += @{ kind = 'alias'; label = [string]$a } }
    foreach ($t in @($Topics | Where-Object { $_ })) {
        $path = [string]$t['path']
        $c += @{ kind = $(if ($t['isNew']) { 'new-topic' } else { 'topic' }); label = @($path.Split('/'))[-1]; path = $path }
    }
    , $c
}

function Get-RelatedPages {
    param($Shortlist, [object[]]$Links = @(), [int]$Count = 3)
    $linked = @($Links | ForEach-Object { [string]$_['target'] })
    , @(@(Get-LkProp $Shortlist 'pages' @()) | Where-Object { $linked -notcontains $_['id'] } | Select-Object -First $Count | ForEach-Object {
        @{ id = $_['id']; title = $_['title']; link = [string](Get-LkProp $_['page'] 'link' '') }
    })
}

function ConvertTo-LinkResult {
    param([object[]]$Links = @())
    , @(foreach ($l in @($Links)) { [ordered]@{ target = $l['target']; title = $l['title']; link = $l['link']; anchor = $l['anchor']; strength = $l['strength']; why = $l['why'] } })
}

function Set-InboxFailed {
    <# Marks the Intake item failed. Not for an answer checked later (-Resume): a check that does not
       fit writes nothing, so the item keeps waiting. #>
    param($Store, $Inbox, [string]$Reason, $Result)
    if (-not $Inbox -or $Inbox['resumed']) { return }
    try { Invoke-Store $Store 'SetInboxStatus' @{ PageId = $Inbox['pageId']; Status = 'failed'; Reason = $Reason; Id = '' } | Out-Null; $Result.inbox = @{ pageId = $Inbox['pageId']; status = 'failed' } }
    catch { $Result.warnings = @($Result.warnings) + "The Intake item could not be marked as failed: $($_.Exception.Message)" }
}

function Set-InboxWaiting {
    <# Copilot was still answering at the end of the wait: the Intake item becomes 'waiting' with the
       request reference, the kind of step and the chat's address; nothing else is written. #>
    param($Store, $Inbox, [string]$Ref, [string]$RequestKind, $Answer, $Result, [datetime]$Now, [string]$Origin = '')
    $r = $Result
    $since = $Now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $args2 = @{ PageId = $Inbox['pageId']; Ref = $Ref; RequestKind = $RequestKind; ChatUrl = [string]$Answer['chatUrl']; Since = $since }
    # The text's origin rides along, so "Check for the answer" files the page with it.
    if ($Origin) { $args2.Origin = $Origin }
    try { Invoke-Store $Store 'SetInboxWaiting' $args2 | Out-Null }
    catch {
        $r.message = "Copilot did not answer in time, and the Intake item could not be marked as waiting: $($_.Exception.Message)"
        Set-InboxFailed $Store $Inbox $r.message $r
        return $r
    }
    $r.status = 'waiting'
    $r.message = 'Copilot is still working on this and did not answer in time. The item waits in your Intake; check for the answer in a few minutes.'
    $r.inbox = @{ pageId = $Inbox['pageId']; status = 'waiting' }
    $r.inboxId = [string]$Inbox['pageId']
    $r.ref = $Ref
    $r
}

function Get-StepAnswer {
    <# The answer to a pipeline step: the reply handed in by "Check for the answer" (-Resume, Copilot
       is not asked again for that step), else Copilot's live answer. #>
    param([scriptblock]$Ask, [string]$Prompt, $Resume)
    if ($Resume) { return @{ ok = $true; pending = $false; text = [string]$Resume['reply']; error = ''; ms = 0 } }
    Invoke-IngestAsk -Ask $Ask -Prompt $Prompt
}

function Get-StepInbox {
    <# The Intake item of this Add: the waiting one (-Resume), or a new one with the request reference.
       Returns the item record, or a string with the reason it could not be written. #>
    param($Store, $Resume, [string]$Title, [string]$Text, [string]$Kind, [string]$Ref, [string]$RequestKind)
    if ($Resume) { return @{ pageId = [string]$Resume['inboxPageId']; resumed = $true } }
    try { Invoke-Store $Store 'CreateInboxItem' @{ Title = $Title; Text = $Text; Kind = $Kind; Ref = $Ref; RequestKind = $RequestKind } }
    catch { "Could not write to the Intake: $($_.Exception.Message)" }
}

function Complete-AddResult {
    param($Result, $Sw)
    $Result.timings.totalMs = [int]$Sw.ElapsedMilliseconds
    $id = if ($Result.page) { [string]$Result.page['id'] } else { '' }
    Write-AppLog info ingest 'Add finished' @{ status = $Result.status; kind = $Result.kind; id = $id; links = @($Result.links).Count; backlinks = $Result.backlinks; dropped = @($Result.dropped).Count; ms = $Result.timings.totalMs; copilotMs = $Result.timings.copilotMs }
    $Result
}

function Invoke-AddRequest {
    <# The Add handler behind POST /api/submit (mode add, or auto when the intent rules say add).
       $Request: @{ text; mode } (mode 'add' or 'auto'). $Store: the adapter (Get-IngestStoreContract).
       $Ask: { param($Prompt) ... } returning Copilot's reply. $Options: Now, MaxPromptChars,
       MaxPages, RelatedCount. -Resume @{ inboxPageId; ref; reply }: continue the Add of a waiting
       Intake item from the answer Receive-AddAnswer found (that step is not asked again; the reply
       must carry the item's ref, and for a link its source; a failure writes nothing).
       Returns the Add result (New-AddResult fields). Never throws. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Request, [Parameter(Mandatory)]$Store, [Parameter(Mandatory)][scriptblock]$Ask, [hashtable]$Options = @{}, [hashtable]$Resume = $null)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $text = [string](Get-LkProp $Request 'text' '')
    $mode = (Get-LkString $Request 'mode').ToLowerInvariant()
    if (-not $mode -or $Resume) { $mode = 'add' }
    $url = Get-PastedUrl $text
    # A dropped file whose OneDrive/SharePoint address was found (2026-11-14, operator: "the link to
    # the original file should be stored"): its link page, summarized from the text read in the
    # window (Options.SourceText), one page per address like a pasted link.
    $fileUrl = Get-LkString $Request 'fileUrl'
    if ($fileUrl -and $fileUrl -match '^(?i)https://[^\s]+$' -and $text.Trim()) {
        $Options = @{} + $Options
        $Options['SourceText'] = $text
        $url = $fileUrl
    }
    $r = New-AddResult -Status 'failed' -Kind $(if ($url) { 'link' } else { 'text' })
    if (-not $text.Trim()) { $r.message = 'There is nothing to add.'; return (Complete-AddResult $r $sw) }
    $missing = Get-MissingStoreFunctions $Store
    if ($missing.Count) { $r.message = "The notebook connection is incomplete ($($missing -join ', '))."; return (Complete-AddResult $r $sw) }
    try { Invoke-Store $Store 'AssertWritable' | Out-Null } catch {
        $r.message = "Nothing was added: $($_.Exception.Message)"
        return (Complete-AddResult $r $sw)
    }
    # A SharePoint, OneDrive or Teams link with the person's own words (D-066): the link's page, summarized by Copilot, with the words in "Your
    # notes". Only internal links: a web address in a note is usually a reference, not the subject.
    # The Intake item keeps the whole text, so "Check for the answer" finds the words again.
    if (-not $url) {
        $ln = Get-LinkWithNotes $text
        if ($ln -and [string](Invoke-Store $Store 'LinkBucket' @{ Url = [string](Invoke-Store $Store 'NormalizeUrl' @{ Url = $ln.url }) }) -eq 'Internal links') {
            $url = $ln.url
            $Options = @{} + $Options
            $Options['LinkNotes'] = $ln.notes
            $Options['IntakeText'] = $text
            $r.kind = 'link'
        }
    }
    try {
        if ($url) { $r = Invoke-LinkAdd -Url $url -Store $Store -Ask $Ask -Options $Options -Result $r -Resume $Resume }
        else {
            # Where the text came from (the "From:" choice; '' = typed): the same check as the server
            # and Edit (Resolve-OriginId); an unknown id is refused before anything is written. Only
            # an item that already waits in the Intake (-Resume: its origin was checked when it was
            # added) is filed as typed when its stored origin is not a known id any more.
            $oc = Resolve-OriginId (Get-LkProp $Request 'origin' $null)
            if (-not $oc.ok -and -not $Resume) { $r.message = "Nothing was added: $($oc.error)"; return (Complete-AddResult $r $sw) }
            $origin = $oc.origin
            # A Teams meeting (D-068): its series and
            # start come from the text, the same day of the same series updates its page.
            $mi = if ($origin -eq 'meeting') { Get-MeetingInfoFromText $text } else { $null }
            if ($mi -and $mi.day) {
                $same = Find-MeetingOccurrence -Index (Invoke-Store $Store 'GetIndex') -Key $mi.key -At $mi.at
                if ($same) {
                    $u = Update-MeetingOccurrence -Store $Store -Page $same -Text $text -Info $mi -Result $r
                    if ($u.status -eq 'updated') { Update-SeriesPage -Store $Store -Ask $Ask -Info $mi -Result $u }
                    # An answer fetched later for a meeting that got its page meanwhile (2026-11-18): the
                    # page is updated and the waiting item filed with it, never a second page.
                    if ($Resume -and $u.status -in 'updated', 'unchanged') {
                        try { Invoke-Store $Store 'SetInboxStatus' @{ PageId = [string]$Resume['inboxPageId']; Status = 'linked'; Reason = ''; Id = (Get-LkString $same 'id') } | Out-Null } catch { }
                        $u.inbox = @{ pageId = [string]$Resume['inboxPageId']; status = 'linked' }
                    }
                    return (Complete-AddResult $u $sw)
                }
                # The same meeting still waits for Copilot from an earlier Add: no second request.
                $w = if ($Resume) { $null } else { Find-WaitingMeeting -Store $Store -Info $mi }
                if ($w) {
                    $r.status = 'waiting'
                    $r.inboxId = Get-LkString $w 'pageId'
                    $r.message = 'This meeting already waits for Copilot from an earlier Add: see "Waiting for Copilot". Nothing new was sent.'
                    return (Complete-AddResult $r $sw)
                }
            }
            if ($mi) { $Options = @{} + $Options; $Options['Meeting'] = $mi }
            $r = Invoke-TextAdd -Text $text -Mode $mode -Store $Store -Ask $Ask -Options $Options -Result $r -Resume $Resume -Origin $origin -AllowDuplicate:(((Get-LkProp $Request 'allowDuplicate' $false) -eq $true) -or [bool]$mi)
        }
    } catch {
        $r.status = 'failed'
        $r.message = "Adding stopped: $($_.Exception.Message)"
    }
    Complete-AddResult $r $sw
}

function Get-MeetingPagesOf {
    <# The meeting pages of series $Key in the index (archived ones left out). #>
    param($Index, [string]$Key)
    # The series page itself (kind series) is the overview, not a meeting of the series.
    @(@(Get-LkProp $Index 'pages' @()) | Where-Object {
            (Get-LkString $_ 'type') -eq 'meeting' -and (Get-LkString $_ 'kind') -ne 'series' -and (Get-LkString $_ 'status') -ne 'archived' -and (Get-LkString $_ 'series') -and (Get-MeetingSeriesKey (Get-LkString $_ 'series')) -eq $Key
        })
}

function Find-MeetingOccurrence {
    <# The page of series $Key for the meeting that starts at $At, or $null: the same day, and the same
       time when both have one (D-068: merged, never duplicated; two meetings of one series on one
       day stay two pages). A page with the exact
       time wins over one without a time. #>
    param($Index, [string]$Key, [string]$At)
    $same = @(Get-MeetingPagesOf $Index $Key | Where-Object { Test-MeetingSameOccurrence (Get-LkString $_ 'meetingAt') $At })
    $exact = @($same | Where-Object { (Get-LkString $_ 'meetingAt') -eq $At })
    if ($exact.Count) { return $exact[0] }
    $same | Select-Object -First 1
}

function Find-SeriesPage {
    <# The series page of series $Key (kind series), or $null. #>
    param($Index, [string]$Key)
    @(@(Get-LkProp $Index 'pages' @()) | Where-Object { (Get-LkString $_ 'kind') -eq 'series' -and (Get-LkString $_ 'status') -ne 'archived' -and (Get-MeetingSeriesKey (Get-LkString $_ 'series')) -eq $Key }) | Select-Object -First 1
}

function Update-SeriesPage {
    <# Writes the series page of a meeting series after one of its meetings was added or updated
       (D-073): made
       the first time, rewritten after: Copilot's summary of the latest meetings (one question; when it
       cannot answer, the page keeps its last summary), the latest meeting, decisions and actions by
       date, who joined and how often, every meeting linked. Only its own body outline is written;
       "Your notes" is written once. A failure is a warning on the Add, never a failed Add. #>
    param($Store, [scriptblock]$Ask, [hashtable]$Info, $Result)
    try {
        $idx = Invoke-Store $Store 'GetIndex'
        $pages = @(Get-MeetingPagesOf $idx $Info.key | Sort-Object { Get-LkString $_ 'meetingAt' } -Descending)
        if (-not $pages.Count) { return }
        $days = @(foreach ($p in $pages) {
                $data = ConvertFrom-MeetingDataValue (Get-LkString $p 'meeting')
                if (-not $data) { try { $data = ConvertFrom-MeetingDataValue (Get-LkString (Get-LkProp (Invoke-Store $Store 'ReadPage' @{ PageId = (Get-LkString $p 'pageId') }) 'meta' $null) 'meeting') } catch { $data = $null } }
                $at = Get-LkString $p 'meetingAt'
                @{ id = (Get-LkString $p 'id'); day = (Get-MeetingDayOf $at); time = (Get-MeetingTimeOf $at); title = (Get-LkString $p 'title'); link = (Get-LkString $p 'link'); summary = (Get-LkString $p 'summary'); data = $data; topics = @(Get-LkProp $p 'topics' @()) }
            })
        $sp = Find-SeriesPage -Index $idx -Key $Info.key
        # Without $Ask (the upgrade at start, before Copilot is connected) no summary is asked: the
        # page keeps its last one, and the next import of the series writes a new one.
        $summary = ''; $ans = @{ ok = $false; error = 'not asked'; ms = 0 }
        if ($Ask) {
            $ref = New-RequestRef
            $ans = Invoke-IngestAsk -Ask $Ask -Prompt (New-SeriesSummaryPrompt -Series $Info.series -Days $days -Ref $ref)
            $Result.timings.copilotMs += $ans.ms
            if ($ans.ok) { $summary = ConvertFrom-SeriesSummaryReply -Reply $ans.text -Ref $ref }
        }
        $fresh = [bool]$summary
        if (-not $summary -and $sp) { $summary = Get-LkString $sp 'summary' }
        $lines = ConvertTo-BodyLines (ConvertTo-SeriesPageText -Series $Info.series -Summary $summary -Days $days)
        $links = @($days | ForEach-Object { @{ target = $_.id; strength = 1; why = 'A meeting of this series.' } })
        if ($sp) {
            Invoke-Store $Store 'UpdatePage' @{ PageId = (Get-LkString $sp 'pageId'); Meta = @{ summary = $summary; links = $links }; Outlines = @(@{ role = 'body'; lines = $lines }); Title = $null } | Out-Null
            Invoke-Store $Store 'IndexUpdatePage' @{ Page = @{ id = (Get-LkString $sp 'id'); summary = $summary; links = $links } } | Out-Null
            $id = Get-LkString $sp 'id'; $title = Get-LkString $sp 'title'
        } else {
            # Its topics: the newest meeting's; they are the series' topics from now on, which every
            # meeting of the series takes (D-074).
            $topics = @(@($days[0].topics) | Where-Object { $_ })
            $id = [string](Invoke-Store $Store 'NewId')
            $title = Format-SeriesPageTitle $Info.series
            $page = @{
                id = $id; type = 'meeting'; bucket = [string](Invoke-Store $Store 'BucketForType' @{ Type = 'meeting' }); title = $title; summary = $summary
                topics = $topics; aliases = @(); links = $links; status = ''; origin = 'meeting'; kind = 'series'; series = [string]$Info.series
                outlines = @(@{ role = 'body'; lines = $lines }, @{ role = 'notes'; lines = (New-LinkNotesLines) })
            }
            $cp = Invoke-Store $Store 'CreatePage' @{ Page = $page }
            $page.pageId = [string]$cp['pageId']; $page.link = [string]$cp['link']; $page.section = [string]$cp['section']
            Invoke-Store $Store 'IndexAddPage' @{ Page = $page } | Out-Null
        }
        $Result['series'] = @{ id = $id; title = $title; meetings = $days.Count; summary = $fresh; made = (-not $sp) }
        if ($Ask -and -not $fresh) { $Result.warnings = @($Result.warnings) + "The series page was written without a new summary: Copilot did not answer ($(if ($ans.error) { $ans.error } else { 'no usable answer' }))." }
    } catch { $Result.warnings = @($Result.warnings) + "The series page could not be written: $($_.Exception.Message)" }
}

# ---------------------------------------------------------------- merge same-meeting copies (2026-11-19)
# Operator: "I also want obsidinote to be able to merge existing items if they are from the same
# meeting series". Two pages of one series for one occurrence (same day; same time when both have
# one) came from versions before the occurrence check of 2026-11-18. "Merge duplicates" on the series
# page keeps one, adds the other's notes and links to it, points links to the other at it, and
# archives the other (restorable). Like Archive, it always asks first.

function Get-MeetingMergeRank {
    <# Which copy of a meeting is kept: one with a start time, then one with its notes as data, then
       one with the series' title, then the newest. A sortable string, highest first. #>
    param($Page)
    $at = Get-LkString $Page 'meetingAt'
    $time = if (Get-MeetingTimeOf $at) { '1' } else { '0' }
    $data = if ((Get-LkString $Page 'meetingData') -eq '1' -or (Get-LkString $Page 'meeting')) { '1' } else { '0' }
    $title = if (Test-MeetingPageTitle -Title (Get-LkString $Page 'title') -Series (Get-LkString $Page 'series') -MeetingAt $at) { '1' } else { '0' }
    "$time$data$title|$(Get-LkString $Page 'created')"
}

function Get-SeriesMergePlan {
    <# The copies of one meeting in series $Key: @{ series; groups = @(@{ keep = @{ id; title };
       extra = @(@{ id; title }) }) }, each group the pages of one occurrence, the kept one first by
       Get-MeetingMergeRank. Pure over the index. #>
    param($Index, [string]$Key)
    $pages = @(Get-MeetingPagesOf $Index $Key | Sort-Object { Get-MeetingMergeRank $_ } -Descending)
    $used = @{}; $groups = New-Object System.Collections.Generic.List[object]
    foreach ($k in $pages) {
        $kid = Get-LkString $k 'id'
        if ($used.ContainsKey($kid)) { continue }
        $used[$kid] = $true
        $extra = @(foreach ($o in $pages) {
                $oid = Get-LkString $o 'id'
                if ($used.ContainsKey($oid) -or -not (Test-MeetingSameOccurrence (Get-LkString $k 'meetingAt') (Get-LkString $o 'meetingAt'))) { continue }
                $used[$oid] = $true
                @{ id = $oid; title = (Get-LkString $o 'title') }
            })
        if ($extra.Count) { $groups.Add(@{ keep = @{ id = $kid; title = (Get-LkString $k 'title') }; extra = $extra }) }
    }
    $series = if ($pages.Count) { Get-LkString $pages[0] 'series' } else { '' }
    @{ series = $series; groups = $groups.ToArray() }
}

function Join-MeetingData {
    <# The notes of two copies of one meeting as one: the kept copy's summary (the other's when it has
       none), and every person, decision and action of both, once each, the kept copy's first. #>
    param($Keep, $Extra)
    if (-not $Keep) { return $Extra }
    if (-not $Extra) { return $Keep }
    $people = New-Object System.Collections.Generic.List[object]; $seen = @{}
    foreach ($p in @(@($Keep.people) + @($Extra.people))) {
        if (-not $p) { continue }
        $k = if ([string]$p.email) { ([string]$p.email).ToLowerInvariant() } else { ([string]$p.name).ToLowerInvariant() }
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true; $people.Add($p)
    }
    $decisions = @(@(@($Keep.decisions) + @($Extra.decisions)) | Where-Object { $_ } | Select-Object -Unique)
    $actions = New-Object System.Collections.Generic.List[object]; $seenA = @{}
    foreach ($a in @(@($Keep.actions) + @($Extra.actions))) {
        if (-not $a -or $seenA.ContainsKey(([string]$a.text).ToLowerInvariant())) { continue }
        $seenA[([string]$a.text).ToLowerInvariant()] = $true; $actions.Add($a)
    }
    @{ summary = $(if ([string]$Keep.summary) { [string]$Keep.summary } else { [string]$Extra.summary }); decisions = $decisions; actions = $actions.ToArray(); people = $people.ToArray() }
}

function Get-PageMeetingData {
    <# A meeting page's notes as data: from its index record, else from the page's own Meta. #>
    param($Store, $Rec)
    $d = ConvertFrom-MeetingDataValue (Get-LkString $Rec 'meeting')
    if ($d) { return $d }
    try { ConvertFrom-MeetingDataValue (Get-LkString (Get-LkProp (Invoke-Store $Store 'ReadPage' @{ PageId = (Get-LkString $Rec 'pageId') }) 'meta' $null) 'meeting') } catch { $null }
}

function Merge-MeetingCopy {
    <# One copy merged into the kept page: notes as data (and the kept page's text written again from
       them when they grew), the copy's links added to the kept page, links to the copy pointed at the
       kept page, then the copy archived. Returns @{ ok; warnings }. #>
    param($Store, [string]$KeepId, [string]$ExtraId)
    $warn = @()
    $map = Get-IndexPageMap (Invoke-Store $Store 'GetIndex')
    $keep = $map[$KeepId]; $extra = $map[$ExtraId]
    # The notes: the kept page's text is ObsidiNote's own body outline, written again in the meeting's
    # format when the other copy added someone or something (the person's "Your notes" stay as they are).
    $kd = Get-PageMeetingData $Store $keep; $xd = Get-PageMeetingData $Store $extra
    $md = Join-MeetingData $kd $xd
    $was = if ($kd) { ConvertTo-MeetingDataValue $kd } else { '' }
    $now = if ($md) { ConvertTo-MeetingDataValue $md } else { '' }
    if ($now -and $now -cne $was) {
        $at = Get-LkString $keep 'meetingAt'
        $notes = @{ date = (Get-MeetingDayOf $at); summary = $md.summary; decisions = @($md.decisions); actions = @($md.actions); attendees = @($md.people | ForEach-Object { @{ name = [string]$_.name; email = [string]$_.email } }); basedOn = '' }
        $text = ConvertTo-MeetingNoteText -Title (Get-LkString $keep 'series') -Day (Get-MeetingDayOf $at) -Time (Get-MeetingTimeOf $at) -Notes $notes
        Invoke-Store $Store 'UpdatePage' @{ PageId = (Get-LkString $keep 'pageId'); Meta = @{ meeting = $now }; Outlines = @(@{ role = 'body'; lines = (ConvertTo-BodyLines $text) }); Title = $null } | Out-Null
        Invoke-Store $Store 'IndexUpdatePage' @{ Page = @{ id = $KeepId; meeting = $now; meetingData = '1' } } | Out-Null
    }
    # The copy's links, on the kept page (never to itself or the copy).
    $have = @(@(Get-LkProp $keep 'links' @()) | ForEach-Object { @{ target = [string](Get-LkProp $_ 'target' (Get-LkProp $_ 't' '')); strength = (Get-LkProp $_ 'strength' (Get-LkProp $_ 's' 1)); why = [string](Get-LkProp $_ 'why' (Get-LkProp $_ 'w' '')) } })
    $haveT = @($have | ForEach-Object { $_.target })
    $add = @(@(Get-LkProp $extra 'links' @()) | ForEach-Object { @{ target = [string](Get-LkProp $_ 'target' (Get-LkProp $_ 't' '')); strength = (Get-LkProp $_ 'strength' (Get-LkProp $_ 's' 1)); why = [string](Get-LkProp $_ 'why' (Get-LkProp $_ 'w' '')) } } |
            Where-Object { $_.target -and $_.target -ne $KeepId -and $_.target -ne $ExtraId -and $haveT -notcontains $_.target })
    if ($add.Count) {
        $e = Edit-Page -Store $Store -Id $KeepId -Changes @{ links = @($have + $add) }
        if ($e.status -notin 'edited', 'unchanged') { $warn += "The links of the other copy were not added: $($e.message)" }
    }
    # Links to the copy (other meetings of the series, pages that cite it) now point at the kept page.
    # Get-IncomingSources returns its list with ',': assigned first, @() of the call would nest it.
    $incoming = Get-IncomingSources -Index (Invoke-Store $Store 'GetIndex') -TargetId $ExtraId
    foreach ($src in $incoming) {
        $sid = [string]$src.id
        if (-not $sid -or $sid -eq $KeepId -or $sid -eq $ExtraId) { continue }
        $rec = (Get-IndexPageMap (Invoke-Store $Store 'GetIndex'))[$sid]
        if (-not $rec -or (Get-LkString $rec 'kind') -eq 'series') { continue }   # the series page is written again after
        $ls = @(@(Get-LkProp $rec 'links' @()) | ForEach-Object { @{ target = [string](Get-LkProp $_ 'target' (Get-LkProp $_ 't' '')); strength = (Get-LkProp $_ 'strength' (Get-LkProp $_ 's' 1)); why = [string](Get-LkProp $_ 'why' (Get-LkProp $_ 'w' '')) } })
        $hasKeep = @($ls | Where-Object { $_.target -eq $KeepId }).Count
        $new = @(foreach ($l in $ls) { if ($l.target -ne $ExtraId) { $l } elseif (-not $hasKeep) { $l.target = $KeepId; $l } })
        $e = Edit-Page -Store $Store -Id $sid -Changes @{ links = $new }
        if ($e.status -notin 'edited', 'unchanged') { $warn += "A link to the other copy on $(Get-LkString $rec 'title') was not moved: $($e.message)" }
    }
    $a = Invoke-PageRetire -Store $Store -Action archive -Ids @($ExtraId)
    $warn += @($a.warnings | Where-Object { $_ })
    @{ ok = ($a.status -eq 'done'); warnings = $warn; message = $a.message }
}

function Invoke-SeriesMerge {
    <# "Merge duplicates" of one meeting series, after the person confirmed: each group of copies of one
       meeting becomes its kept page (Merge-MeetingCopy), then the series page is written again without
       asking Copilot. Returns @{ status = merged | nothing | refused | partial | failed; message;
       merged (copies archived); groups; warnings; ms }. Never throws. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Store, [string]$Key)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = [ordered]@{ status = 'failed'; message = ''; merged = 0; groups = @(); warnings = @(); ms = 0 }
    try {
        try { Invoke-Store $Store 'AssertWritable' | Out-Null } catch { $r.status = 'refused'; $r.message = "Nothing was merged: $($_.Exception.Message)"; return $r }
        $plan = Get-SeriesMergePlan -Index (Invoke-Store $Store 'GetIndex') -Key $Key
        $r.groups = @($plan.groups)
        if (-not @($plan.groups).Count) { $r.status = 'nothing'; $r.message = 'No meeting of this series has a second copy.'; return $r }
        $failed = 0
        foreach ($g in @($plan.groups)) {
            foreach ($x in @($g.extra)) {
                try {
                    $m = Merge-MeetingCopy -Store $Store -KeepId $g.keep.id -ExtraId $x.id
                    $r.warnings = @($r.warnings) + @($m.warnings)
                    if ($m.ok) { $r.merged++ } else { $failed++; $r.warnings = @($r.warnings) + "$($x.title) was not archived: $($m.message)" }
                } catch { $failed++; $r.warnings = @($r.warnings) + "$($x.title) was not merged: $($_.Exception.Message)" }
            }
        }
        $res = @{ warnings = @(); timings = @{ copilotMs = 0 } }
        Update-SeriesPage -Store $Store -Ask $null -Info @{ key = $Key; series = $plan.series } -Result $res
        $r.warnings = @($r.warnings) + @($res.warnings)
        $r.status = if ($failed) { 'partial' } else { 'merged' }
        $r.message = "Merged $($r.merged) copy(ies) of a meeting into the kept page; the copies are in the Archive (Restore brings one back)."
    } catch { $r.status = 'failed'; $r.message = "The merge stopped: $($_.Exception.Message)" }
    finally {
        $r.ms = [int]$sw.ElapsedMilliseconds
        Write-AppLog info ingest 'Series merge finished' @{ status = $r.status; merged = $r.merged; groups = @($r.groups).Count; ms = $r.ms }
    }
    $r
}

function Find-WaitingMeeting {
    <# The Intake item of the same meeting that still waits for Copilot (@{ pageId; text }), or $null.
       Uses the store's optional WaitingTexts; an older store has none and finds nothing. #>
    param($Store, [hashtable]$Info)
    if (-not ((Get-LkProp $Store 'WaitingTexts' $null) -is [scriptblock])) { return $null }
    $ws = Invoke-Store $Store 'WaitingTexts'   # returned with ',': assigned first, @() of the call would nest it
    foreach ($w in @($ws | Where-Object { $_ })) {
        $o = Get-MeetingInfoFromText (Get-LkString $w 'text')
        if ($o -and $o.key -eq $Info.key -and (Test-MeetingSameOccurrence $o.at $Info.at)) { return $w }
    }
    $null
}

function Find-MeetingPrevious {
    <# The latest page of series $Key that started before $At ("yyyy-MM-ddTHH:mm" or a day), or $null. #>
    param($Index, [string]$Key, [string]$At)
    @(Get-MeetingPagesOf $Index $Key | Where-Object { $a = Get-LkString $_ 'meetingAt'; $a -and (-not $At -or [string]::CompareOrdinal($a, $At) -lt 0) } |
            Sort-Object { Get-LkString $_ 'meetingAt' } -Descending) | Select-Object -First 1
}

function Update-MeetingOccurrence {
    <# The same meeting imported again (a later transcript): its page's text (ObsidiNote's own body
       outline) and start are replaced. Copilot is not asked again; the summary, topics, links, tags
       and "Your notes" stay. Returns the Add result with status updated (no undo: the page stays). #>
    param($Store, $Page, [string]$Text, [hashtable]$Info, $Result)
    $r = $Result
    $id = Get-LkString $Page 'id'
    $pageId = Get-LkString $Page 'pageId'
    $lines = ConvertTo-BodyLines $Text
    $hash = Get-SummaryHash (Get-LinesPlainText $lines)
    # The same notes again: nothing is written (2026-11-18). The hash is on the page (obsn.summaryHash)
    # and in the index record of this session; a record loaded at start may lack it, so the page is read.
    $had = Get-LkString $Page 'summaryHash'
    if (-not $had) { try { $had = Get-LkString (Get-LkProp (Invoke-Store $Store 'ReadPage' @{ PageId = $pageId }) 'meta' $null) 'summaryHash' } catch { $had = '' } }
    $atNow = Get-LkString $Page 'meetingAt'
    if ($had -and $had -eq $hash -and ($atNow -eq $Info.at -or -not (Get-MeetingTimeOf $Info.at))) {
        $r.status = 'unchanged'
        $r.message = "Already up to date: $(Get-LkString $Page 'title'). Nothing was written."
        $r.page = Get-PageView -Page (@{} + $Page) -Vault ([string](Invoke-Store $Store 'VaultName'))
        return $r
    }
    # A start time is never lost: a page with a time keeps it when the new notes have none.
    $at = if ((Get-MeetingTimeOf $Info.at) -or -not (Get-MeetingTimeOf $atNow)) { $Info.at } else { $atNow }
    $data = ConvertTo-MeetingDataValue (Get-MeetingDataFromText $Text)
    try {
        Invoke-Store $Store 'UpdatePage' @{ PageId = $pageId; Meta = @{ meetingAt = $at; series = $Info.series; summaryHash = $hash; meeting = $data }; Outlines = @(@{ role = 'body'; lines = $lines }); Title = $null } | Out-Null
        Invoke-Store $Store 'IndexUpdatePage' @{ Page = @{ id = $id; meetingAt = $at; series = $Info.series; summaryHash = $hash; meeting = $data; meetingData = $(if ($data) { '1' } else { 'none' }) } } | Out-Null
    } catch { $r.message = "This meeting is in your wiki already, and its page could not be updated: $($_.Exception.Message)"; return $r }
    $rec = (Get-IndexPageMap (Invoke-Store $Store 'GetIndex'))[$id]
    $r.status = 'updated'
    $r.message = "Updated: $(Get-LkString $Page 'title'). Its text was read again; its topics, links and your notes stay."
    $r.page = Get-PageView -Page (@{} + $(if ($rec) { $rec } else { $Page })) -Vault ([string](Invoke-Store $Store 'VaultName'))
    $r
}

function Invoke-TextAdd {
    param([string]$Text, [string]$Mode, $Store, [scriptblock]$Ask, [hashtable]$Options, $Result, $Resume = $null, [string]$Origin = '', [switch]$AllowDuplicate)
    $r = $Result
    $r.text = $Text
    $now = Get-IngestNow $Options
    $idx = Invoke-Store $Store 'GetIndex'
    $types = @(Invoke-Store $Store 'TypeList')
    $ref = if ($Resume) { [string]$Resume['ref'] } else { New-RequestRef }

    $t0 = [Diagnostics.Stopwatch]::StartNew()
    $inbox = Get-StepInbox -Store $Store -Resume $Resume -Title (Get-InboxTitle $Text) -Text $Text -Kind 'text' -Ref $ref -RequestKind 'classify'
    if ($inbox -is [string]) { $r.message = $inbox; return $r }
    $r.inbox = @{ pageId = $inbox['pageId']; status = $(if ($Resume) { 'waiting' } else { 'new' }) }
    $r.timings.inboxMs = [int]$t0.ElapsedMilliseconds

    $sl = Get-LinkShortlist -Index $idx -Text $Text -MaxChars (Get-IngestOption $Options 'MaxPromptChars' 12000) -MaxPages (Get-IngestOption $Options 'MaxPages' 60)
    $prompt = New-LinkPrompt -Text $Text -Shortlist $sl -Types $types -Today $now -Ref $ref
    $ans = Get-StepAnswer -Ask $Ask -Prompt $prompt -Resume $Resume
    $r.timings.copilotMs += $ans.ms
    if ($ans['pending']) { return (Set-InboxWaiting $Store $inbox $ref 'classify' $ans $r $now $Origin) }
    if (-not $ans.ok) { $r.message = $ans.error; Set-InboxFailed $Store $inbox $ans.error $r; return $r }
    $json = Get-ReplyJson $ans.text
    if (-not $json.ok) { $r.message = $json.error; Set-InboxFailed $Store $inbox $json.error $r; return $r }
    $rc = Test-ReplyRef -Reply $json.value -Ref $ref -Required:([bool]$Resume)
    if (-not $rc.ok) { $r.message = $rc.error; if ($Resume) { $r.status = 'mismatch' }; Set-InboxFailed $Store $inbox $rc.error $r; return $r }
    $v = Test-LinkReply -Reply $json.value -Index $idx -Shortlist $sl -Text $Text -Types $types -SkipDuplicateTitle:$AllowDuplicate
    $r.dropped = @($v.dropped)
    if (-not $v.ok) {
        $r.message = ($v.errors -join ' ')
        # duplicateOf: the window offers "Open it" and "Add anyway" (allowDuplicate; 2026-11-17).
        if ($v.duplicateOf) { $r.duplicateOf = [string]$v.duplicateOf; $r.related = @(@{ id = $v.duplicateOf; title = [string](Get-LkProp (Get-IndexPageMap $idx)[$v.duplicateOf] 'title' ''); link = [string](Get-LkProp (Get-IndexPageMap $idx)[$v.duplicateOf] 'link' '') }) }
        Set-InboxFailed $Store $inbox $r.message $r
        return $r
    }
    $val = $v.value
    # A Teams meeting's notes (origin "meeting", the window's Meetings, 2026-11-17) are a meeting page,
    # whatever type Copilot proposed: the person picked a meeting, and Meetings is where it belongs.
    if ($Origin -eq 'meeting' -and $types -contains 'meeting') { $val.type = 'meeting'; $val.intent = 'add' }
    # A meeting of a series: ObsidiNote names the page "<series> . <day>" and links it to the series'
    # previous meeting, so the occurrences form a chain (D-068).
    $mi = Get-IngestOption $Options 'Meeting' $null
    if ($mi -and $val.type -eq 'meeting') {
        # A second meeting of the series on the same day (another time): its title carries the time.
        $sameDay = @(Get-MeetingPagesOf $idx $mi.key | Where-Object { (Get-MeetingDayOf (Get-LkString $_ 'meetingAt')) -eq $mi.day })
        if ($mi.day) { $val.title = Format-MeetingPageTitle -Series $mi.series -Day $mi.day -Time $(if ($sameDay.Count) { Get-MeetingTimeOf $mi.at } else { '' }) }
        # One topic per series (D-074): a series that has its page files the meeting
        # under the series page's topics, whatever Copilot proposed for this one.
        $sp = Find-SeriesPage -Index $idx -Key $mi.key
        $spTopics = @(if ($sp) { @(Get-LkProp $sp 'topics' @()) | Where-Object { $_ } })
        if ($spTopics.Count) { $val.topics = @($spTopics | ForEach-Object { @{ path = [string]$_ } }) }
        $prev = Find-MeetingPrevious -Index $idx -Key $mi.key -At $mi.at
        if ($prev -and -not @($val.links | Where-Object { $_['target'] -eq $prev.id }).Count) {
            $val.links = @($val.links) + @(@{ target = [string]$prev.id; title = [string]$prev.title; link = [string](Get-LkProp $prev 'link' ''); anchor = ''; strength = 1; why = 'The previous meeting of this series.' })
        }
    }
    if ($val.intent -eq 'ask' -and $Mode -eq 'auto') {
        try { Invoke-Store $Store 'DeletePage' @{ PageId = $inbox['pageId'] } | Out-Null; $r.inbox = @{ pageId = $inbox['pageId']; status = 'removed' } } catch { Set-InboxFailed $Store $inbox 'Looks like a question' $r }
        $r.status = 'ask-instead'
        $r.message = 'This looks like a question. Ask it instead?'
        return $r
    }
    # A journal entry goes into today's page (D-060). A store without
    # JournalEntry (an older kit) files it as its own page, as before.
    if ($val.type -eq 'log' -and (Get-LkProp $Store 'JournalEntry' $null) -is [scriptblock]) {
        return (Invoke-JournalAdd -Store $Store -Index $idx -Value $val -Text $Text -Ref $ref -Now $now -Origin $Origin -Inbox $inbox -Result $r -Shortlist $sl -Options $Options)
    }

    $t1 = [Diagnostics.Stopwatch]::StartNew()
    $id = [string](Invoke-Store $Store 'NewId')
    $bucket = [string](Invoke-Store $Store 'BucketForType' @{ Type = $val.type })
    $body = Add-AnchorLinks -Lines (ConvertTo-BodyLines $Text) -Links $val.links
    $page = @{
        id = $id; type = $val.type; bucket = $bucket; title = $val.title; summary = $val.summary
        topics = @($val.topics | ForEach-Object { $_['path'] }); aliases = @($val.aliases)
        links = @($val.links | ForEach-Object { @{ target = $_['target']; strength = $_['strength']; why = $_['why'] } })
        status = ''; origin = $Origin
        outlines = @(@{ role = 'body'; lines = $body })
    }
    if ($mi -and $val.type -eq 'meeting') {
        $page.series = [string]$mi.series; $page.meetingAt = [string]$mi.at
        # The notes' hash, so the same notes imported again write nothing (Update-MeetingOccurrence).
        $page.summaryHash = Get-SummaryHash (Get-LinesPlainText (ConvertTo-BodyLines $Text))
        # The notes in structured form, for the series page (2026-11-19).
        $page.meeting = ConvertTo-MeetingDataValue (Get-MeetingDataFromText $Text)
        $page.meetingData = $(if ($page.meeting) { '1' } else { 'none' })
        # "Your notes", written once now and never by a later import (2026-11-18), as on a link page.
        $page.outlines = @($page.outlines) + @(@{ role = 'notes'; lines = (New-LinkNotesLines) })
    }
    try { $cp = Invoke-Store $Store 'CreatePage' @{ Page = $page } }
    catch { $r.message = "Could not write the page: $($_.Exception.Message)"; Set-InboxFailed $Store $inbox $r.message $r; return $r }
    $page.pageId = [string]$cp['pageId']; $page.link = [string]$cp['link']; $page.section = [string]$cp['section']

    $targets = @($val.links | ForEach-Object { [string]$_['target'] })
    $bl = Update-Backlinks -Store $Store -Index $idx -Targets $targets -ExcludeId $id -Add @{ id = $id; title = $page.title; link = $page.link }
    $r.backlinks = $bl.count
    $r.warnings = @($r.warnings) + @($bl.warnings)
    $r.timings.writeMs = [int]$t1.ElapsedMilliseconds

    $t2 = [Diagnostics.Stopwatch]::StartNew()
    try { Invoke-Store $Store 'IndexAddPage' @{ Page = $page } | Out-Null }
    catch { $r.warnings = @($r.warnings) + "The index was not updated; the next start adds the page to Unfiled ($($_.Exception.Message))." }
    $r.timings.indexMs = [int]$t2.ElapsedMilliseconds

    try { Invoke-Store $Store 'SetInboxStatus' @{ PageId = $inbox['pageId']; Status = 'linked'; Reason = ''; Id = $id } | Out-Null; $r.inbox = @{ pageId = $inbox['pageId']; status = 'linked' } }
    catch { $r.warnings = @($r.warnings) + "The Intake item was not marked as filed: $($_.Exception.Message)" }

    $r.status = 'added'
    $r.message = "Added: $($page.title)"
    $r.page = Get-PageView -Page $page -Vault ([string](Invoke-Store $Store 'VaultName'))
    $r.chips = Get-Chips -Type $val.type -Aliases $val.aliases -Topics $val.topics
    $r.links = ConvertTo-LinkResult $val.links
    $r.related = Get-RelatedPages -Shortlist $sl -Links $val.links -Count (Get-IngestOption $Options 'RelatedCount' 3)
    $r.undo = @{ id = $id; pageId = $page.pageId; targets = $targets }
    # A meeting of a series: its series page is written again (2026-11-19).
    if ($mi -and $val.type -eq 'meeting') { Update-SeriesPage -Store $Store -Ask $Ask -Info $mi -Result $r }
    $r
}

function Invoke-JournalAdd {
    <# The journal step of a text Add: the entry goes into today's day page (made when there is none
       yet). Its links get "Linked from" on their targets (only targets the day did not link before), the
       day's index record is replaced, the Intake item is filed with the day page's id. The undo record
       names the entry (entry = its request reference), so Undo takes out only this entry. #>
    param($Store, $Index, $Value, [string]$Text, [string]$Ref, [datetime]$Now, [string]$Origin, $Inbox, $Result, $Shortlist, [hashtable]$Options)
    $r = $Result
    $t1 = [Diagnostics.Stopwatch]::StartNew()
    $entry = New-JournalEntry -Ref $Ref -Now $Now -Value $Value
    $lines = New-JournalEntryLines -Entry $entry -Body (Add-AnchorLinks -Lines (ConvertTo-BodyLines $Text) -Links $Value.links)
    $title = Get-JournalDayTitle -Now $Now
    $day = Find-JournalDay -Pages @(Get-LkProp $Index 'pages' @()) -Title $title
    $before = if ($day) { @(Get-JournalTargets @(Get-LkProp $day 'links' @())) } else { @() }
    $entries = @(if ($day) { @(Get-LkProp $day 'entries' @()) }) + @($entry)
    $m = Merge-JournalDay -Entries $entries
    try {
        if ($day) {
            Invoke-Store $Store 'JournalEntry' @{ PageId = [string]$day['pageId']; Lines = $lines; Meta = @{ topics = $m.topics; links = $m.links; summary = $m.summary; entries = $entries } } | Out-Null
            $page = @{}
            foreach ($k in @($day.Keys)) { $page[$k] = $day[$k] }
            $page.topics = $m.topics; $page.links = $m.links; $page.summary = $m.summary; $page.entries = $entries
        } else {
            $id = [string](Invoke-Store $Store 'NewId')
            $bucket = [string](Invoke-Store $Store 'BucketForType' @{ Type = 'log' })
            $page = @{ id = $id; type = 'log'; bucket = $bucket; title = $title; summary = $m.summary; topics = $m.topics; aliases = @(); links = $m.links; status = ''; origin = $Origin; entries = $entries; outlines = @(@{ role = 'body'; lines = $lines }) }
            $cp = Invoke-Store $Store 'CreatePage' @{ Page = $page }
            $page.pageId = [string]$cp['pageId']; $page.link = [string]$cp['link']; $page.section = [string]$cp['section']
            $page.Remove('outlines')
        }
    } catch { $r.message = "Could not write the journal page: $($_.Exception.Message)"; Set-InboxFailed $Store $Inbox $r.message $r; return $r }
    $id = [string]$page['id']
    $new = @(Get-JournalTargets @($entry.links) | Where-Object { $before -notcontains $_ })
    $bl = Update-Backlinks -Store $Store -Index $Index -Targets $new -ExcludeId $id -Add @{ id = $id; title = $title; link = [string]$page['link'] }
    $r.backlinks = $bl.count
    $r.warnings = @($r.warnings) + @($bl.warnings)
    $r.timings.writeMs = [int]$t1.ElapsedMilliseconds
    $t2 = [Diagnostics.Stopwatch]::StartNew()
    try { Invoke-Store $Store 'IndexAddPage' @{ Page = $page } | Out-Null }
    catch { $r.warnings = @($r.warnings) + "The index was not updated; the next start reads the day page again ($($_.Exception.Message))." }
    $r.timings.indexMs = [int]$t2.ElapsedMilliseconds
    try { Invoke-Store $Store 'SetInboxStatus' @{ PageId = $Inbox['pageId']; Status = 'linked'; Reason = ''; Id = $id } | Out-Null; $r.inbox = @{ pageId = $Inbox['pageId']; status = 'linked' } }
    catch { $r.warnings = @($r.warnings) + "The Intake item was not marked as filed: $($_.Exception.Message)" }
    $r.status = 'added'
    $r.message = "Added to the journal of ${title}: $($entry.title)"
    $r.page = Get-PageView -Page $page -Vault ([string](Invoke-Store $Store 'VaultName'))
    $r.chips = Get-Chips -Type 'log' -Aliases $Value.aliases -Topics $Value.topics
    $r.links = ConvertTo-LinkResult $Value.links
    $r.related = Get-RelatedPages -Shortlist $Shortlist -Links $Value.links -Count (Get-IngestOption $Options 'RelatedCount' 3)
    $r.undo = @{ id = $id; pageId = [string]$page['pageId']; targets = $new; entry = $Ref }
    $r.journal = @{ day = $title; entry = $Ref; entries = $entries.Count; newDay = (-not $day) }
    $r
}

function Undo-JournalEntry {
    <# Undo of one journal entry: when the day page has other entries, only this entry leaves the page
       (Remove-ObsnBodyEntry: only when its line is still where it was written), the day's topics, links
       and summary are worked out again, and the targets the day no longer links lose it from their
       "Linked from". Returns $null when this entry is the day's only one (the caller removes the page). #>
    param($Store, $Index, [string]$Id, [string]$Entry, $Result)
    $rec = (Get-IndexPageMap $Index)[$Id]
    if (-not $rec) { return $null }
    $entries = @(Get-LkProp $rec 'entries' @())
    $i = Get-JournalEntryIndex -Entries $entries -Ref $Entry
    if ($i -lt 0) { $Result.message = 'This entry is no longer on its day page.'; return $Result }
    if ($entries.Count -le 1) { return $null }
    $gone = $entries[$i]
    $rest = @(for ($k = 0; $k -lt $entries.Count; $k++) { if ($k -ne $i) { $entries[$k] } })
    $m = Merge-JournalDay -Entries $rest
    $heading = Get-ObsnEntryHeading -At ([string](Get-LkProp $gone 'at' '')) -Title ([string](Get-LkProp $gone 'title' ''))
    Invoke-Store $Store 'JournalEntry' @{ PageId = [string](Get-LkProp $rec 'pageId' ''); Index = $i; Heading = $heading; Meta = @{ topics = $m.topics; links = $m.links; summary = $m.summary; entries = $rest } } | Out-Null
    $page = @{}
    foreach ($k in @($rec.Keys)) { $page[$k] = $rec[$k] }
    $page.topics = $m.topics; $page.links = $m.links; $page.summary = $m.summary; $page.entries = $rest
    $keep = @(Get-JournalTargets $m.links)
    $dropped = @(Get-JournalTargets @(Get-LkProp $rec 'links' @()) | Where-Object { $keep -notcontains $_ })
    $bl = Update-Backlinks -Store $Store -Index $Index -Targets $dropped -ExcludeId $Id
    try { Invoke-Store $Store 'IndexAddPage' @{ Page = $page } | Out-Null }
    catch { $Result.warnings = @($Result.warnings) + "The index was not updated; the next start reads the day page again ($($_.Exception.Message))." }
    $Result.backlinks = $bl.count
    $Result.warnings = @($Result.warnings) + @($bl.warnings)
    $Result.status = 'undone'
    $Result.entry = $Entry
    $Result.message = "Undone. The entry was taken out of the journal of $([string](Get-LkProp $rec 'title' ''))."
    $Result
}

function Invoke-Relink {
    <# Linking for a link page's summary text (the second Copilot call). Returns @{ ok; error; v; sl; ms }. #>
    param($Index, [string]$Text, [string]$Type, [string]$SelfId, $Store, [scriptblock]$Ask, [hashtable]$Options, [datetime]$Now)
    $types = @(Invoke-Store $Store 'TypeList')
    $ex = if ($SelfId) { @($SelfId) } else { @() }
    $sl = Get-LinkShortlist -Index $Index -Text $Text -MaxChars (Get-IngestOption $Options 'MaxPromptChars' 12000) -MaxPages (Get-IngestOption $Options 'MaxPages' 60) -ExcludeIds $ex
    $ref = New-RequestRef
    $prompt = New-LinkPrompt -Text $Text -Shortlist $sl -Types $types -FixedType $Type -Today $Now -Ref $ref
    $ans = Invoke-IngestAsk -Ask $Ask -Prompt $prompt
    if (-not $ans.ok) { return @{ ok = $false; error = $ans.error; v = $null; sl = $sl; ms = $ans.ms } }
    $json = Get-ReplyJson $ans.text
    if (-not $json.ok) { return @{ ok = $false; error = $json.error; v = $null; sl = $sl; ms = $ans.ms } }
    $rc = Test-ReplyRef -Reply $json.value -Ref $ref
    if (-not $rc.ok) { return @{ ok = $false; error = $rc.error; v = $null; sl = $sl; ms = $ans.ms } }
    $v = Test-LinkReply -Reply $json.value -Index $Index -Shortlist $sl -Text $Text -Types $types -FixedType $Type -SelfId $SelfId -SkipDuplicateTitle
    if (-not $v.ok) { return @{ ok = $false; error = ($v.errors -join ' '); v = $v; sl = $sl; ms = $ans.ms } }
    @{ ok = $true; error = ''; v = $v; sl = $sl; ms = $ans.ms }
}

function Invoke-LinkAdd {
    param([string]$Url, $Store, [scriptblock]$Ask, [hashtable]$Options, $Result, $Resume = $null)
    $r = $Result
    $r.text = $Url
    $now = Get-IngestNow $Options
    $today = $now.ToString('yyyy-MM-dd')
    $norm = [string](Invoke-Store $Store 'NormalizeUrl' @{ Url = $Url })
    $existing = Invoke-Store $Store 'FindPageByUrl' @{ Url = $norm }
    if ($existing -and $Resume) {
        $r.message = "A page for this link exists already ($([string](Get-LkProp $existing 'id' ''))); use Update on it."
        return $r
    }
    $notes = [string](Get-IngestOption $Options 'LinkNotes' '')
    if ($existing) {
        # One page per link: pasting it again updates that page. "Your notes" is written once, when
        # the page is made, so words pasted with the link now are not written; the result says so.
        $u = Update-LinkSummary -Store $Store -Ask $Ask -Id ([string](Get-LkProp $existing 'id' '')) -SeenAgain -Options $Options
        if ($notes) { $u.warnings = @($u.warnings) + 'Your words were not added: this link has a page already, and its "Your notes" part is changed only by you, in OneNote.' }
        return $u
    }
    $bucket = [string](Invoke-Store $Store 'LinkBucket' @{ Url = $norm })
    $type = if ($bucket -eq 'Internal links') { 'link-internal' } else { 'link-web' }
    $idx = Invoke-Store $Store 'GetIndex'
    $ref = if ($Resume) { [string]$Resume['ref'] } else { New-RequestRef }

    $t0 = [Diagnostics.Stopwatch]::StartNew()
    $inboxText = [string](Get-IngestOption $Options 'IntakeText' '')
    $inbox = Get-StepInbox -Store $Store -Resume $Resume -Title (Get-InboxTitle $norm) -Text $(if ($inboxText) { $inboxText } else { $Url }) -Kind 'link' -Ref $ref -RequestKind 'linkSummary'
    if ($inbox -is [string]) { $r.message = $inbox; return $r }
    $r.inbox = @{ pageId = $inbox['pageId']; status = $(if ($Resume) { 'waiting' } else { 'new' }) }
    $r.timings.inboxMs = [int]$t0.ElapsedMilliseconds

    $ans = Get-StepAnswer -Ask $Ask -Prompt (New-LinkSummaryPrompt -Url $norm -Bucket $bucket -Today $now -Ref $ref -SourceText ([string](Get-IngestOption $Options 'SourceText' ''))) -Resume $Resume
    $r.timings.copilotMs += $ans.ms
    if ($ans['pending']) { return (Set-InboxWaiting $Store $inbox $ref 'linkSummary' $ans $r $now) }
    if (-not $ans.ok) { $r.message = $ans.error; Set-InboxFailed $Store $inbox $ans.error $r; return $r }
    $json = Get-ReplyJson $ans.text
    if (-not $json.ok) { $r.message = $json.error; Set-InboxFailed $Store $inbox $json.error $r; return $r }
    $rc = Test-ReplyRef -Reply $json.value -Ref $ref -Required:([bool]$Resume)
    if ($rc.ok -and $Resume) {
        # An answer read from the chat later must be about this item's link.
        $src = Get-LkString $json.value 'source'
        $srcNorm = if ($src) { [string](Invoke-Store $Store 'NormalizeUrl' @{ Url = $src }) } else { '' }
        if ($srcNorm -ne $norm) { $rc = @{ ok = $false; error = "The answer is about another link than this item's link." } }
    }
    if (-not $rc.ok) { $r.message = $rc.error; if ($Resume) { $r.status = 'mismatch' }; Set-InboxFailed $Store $inbox $rc.error $r; return $r }
    $sum = ConvertTo-LinkSummary -Reply $json.value -Bucket $bucket
    if (-not $sum.ok) { $r.message = $sum.error; Set-InboxFailed $Store $inbox $sum.error $r; return $r }

    $val = @{ title = ''; summary = ''; topics = @(); links = @(); aliases = @() }
    $sl = $null
    $checkStatus = ''
    if ($sum.readable) {
        $s = $sum.summary
        $rl = Invoke-Relink -Index $idx -Text (Get-LinkSummaryText $s) -Type $type -SelfId '' -Store $Store -Ask $Ask -Options $Options -Now $now
        $r.timings.copilotMs += $rl.ms
        $sl = $rl.sl
        if ($rl.ok) { $val = $rl.v.value; $r.dropped = @($rl.v.dropped) }
        else { $r.warnings = @($r.warnings) + "The link was summarized but not linked; it stays Unfiled until it is checked again ($($rl.error))." }
        $title = $s.title
        $oneLine = if ($val.summary) { $val.summary } else { Limit-Sentence $s.summary }
    } else {
        $s = $null
        $title = Get-InboxTitle $norm
        $oneLine = ''
        $checkStatus = 'Could not be read on {0}: {1}.' -f $today, $(if ($sum.problem -eq 'no-access') { 'no access' } elseif ($sum.problem -eq 'not-found') { 'not found' } else { 'the source could not be read' })
        $r.warnings = @($r.warnings) + $checkStatus
    }

    $t1 = [Diagnostics.Stopwatch]::StartNew()
    $id = [string](Invoke-Store $Store 'NewId')
    $sumLines = Add-AnchorLinks -Lines (New-LinkSummaryLines -Url $norm -Summary $s -Problem $sum.problem -Today $now) -Links $val.links
    $page = @{
        id = $id; type = $type; bucket = $bucket; title = $title; summary = $oneLine
        topics = @($val.topics | ForEach-Object { $_['path'] }); aliases = @($val.aliases)
        links = @($val.links | ForEach-Object { @{ target = $_['target']; strength = $_['strength']; why = $_['why'] } })
        status = ''; url = $norm; host = (Get-UrlHostName $norm)
        kind = $(if ($s) { $s.kind } else { '' })
        summarizedAt = $(if ($s) { $today } else { '' })
        linkSummary = $(if ($s) { ConvertTo-LkJson $s } else { '' })
        summaryHash = (Get-SummaryHash (Get-LinesPlainText $sumLines))
        history = '[]'; seenAt = ''; checkStatus = $checkStatus
        outlines = @(
            @{ role = 'summary'; lines = $sumLines },
            @{ role = 'checked'; lines = (New-LinkCheckedLines -SummarizedAt $(if ($s) { $today } else { '' }) -CheckStatus $checkStatus) },
            @{ role = 'notes'; lines = (New-LinkNotesLines -Text $notes) }
        )
    }
    try { $cp = Invoke-Store $Store 'CreatePage' @{ Page = $page } }
    catch { $r.message = "Could not write the page: $($_.Exception.Message)"; Set-InboxFailed $Store $inbox $r.message $r; return $r }
    $page.pageId = [string]$cp['pageId']; $page.link = [string]$cp['link']; $page.section = [string]$cp['section']

    $targets = @($val.links | ForEach-Object { [string]$_['target'] })
    $bl = Update-Backlinks -Store $Store -Index $idx -Targets $targets -ExcludeId $id -Add @{ id = $id; title = $page.title; link = $page.link }
    $r.backlinks = $bl.count
    $r.warnings = @($r.warnings) + @($bl.warnings)
    $r.timings.writeMs = [int]$t1.ElapsedMilliseconds

    $t2 = [Diagnostics.Stopwatch]::StartNew()
    try { Invoke-Store $Store 'IndexAddPage' @{ Page = $page } | Out-Null }
    catch { $r.warnings = @($r.warnings) + "The index was not updated; the next start adds the page to Unfiled ($($_.Exception.Message))." }
    $r.timings.indexMs = [int]$t2.ElapsedMilliseconds

    try { Invoke-Store $Store 'SetInboxStatus' @{ PageId = $inbox['pageId']; Status = 'linked'; Reason = ''; Id = $id } | Out-Null; $r.inbox = @{ pageId = $inbox['pageId']; status = 'linked' } }
    catch { $r.warnings = @($r.warnings) + "The Intake item was not marked as filed: $($_.Exception.Message)" }

    $r.status = 'added'
    $r.message = "Added: $title"
    $r.page = Get-PageView -Page $page -Vault ([string](Invoke-Store $Store 'VaultName'))
    $r.chips = Get-Chips -Type $type -Aliases $val.aliases -Topics $val.topics
    $r.links = ConvertTo-LinkResult $val.links
    if ($sl) { $r.related = Get-RelatedPages -Shortlist $sl -Links $val.links -Count (Get-IngestOption $Options 'RelatedCount' 3) }
    $r.update = [ordered]@{ old = $null; new = $s; diff = $null; oldAt = ''; newAt = $page.summarizedAt; review = @() }
    $r.undo = @{ id = $id; pageId = $page.pageId; targets = $targets }
    $r
}

function Limit-Sentence {
    param([string]$Text, [int]$Max = 200)
    $t = ($Text -replace '\s+', ' ').Trim()
    $m = [regex]::Match($t, '^.+?[.!?](?=\s|$)')
    if ($m.Success) { $t = $m.Value }
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3).TrimEnd() + '...' }
    $t
}

function Get-ChatAnswerFor {
    <# What a read of the Copilot chat holds for request $Ref (pure): @{ status; message; reply }.
       status 'found' with the reply text (the LAST answer whose "ref" is $Ref; answers without it or
       with another reference are never used), else 'still-waiting' or 'mismatch' with the reason.
       $Read: the chat reader's record @{ state = read|busy|unavailable; text; busy; message }. #>
    param($Read, [string]$Ref)
    $state = Get-LkString $Read 'state'
    if ($state -eq 'busy') { return @{ status = 'still-waiting'; message = 'Copilot is busy with another answer right now. Try again in a minute.'; reply = '' } }
    if ($state -ne 'read') {
        $why = Get-LkString $Read 'message'
        return @{ status = 'still-waiting'; message = "The Copilot chat could not be read$(if ($why) { " ($why)" }). Try again later."; reply = '' }
    }
    # Returned as one list (", array"): assigned as is, not wrapped in @() (that nests it).
    $objs = Get-ReplyJsonObjects (Get-LkString $Read 'text')
    $hits = @($objs | Where-Object { (Get-LkString $_ 'ref').Trim() -eq $Ref })
    if ($hits.Count) { return @{ status = 'found'; message = ''; reply = (ConvertTo-Json -InputObject $hits[-1] -Depth 12 -Compress) } }
    if ([bool](Get-LkProp $Read 'busy' $false) -or -not $objs.Count) {
        return @{ status = 'still-waiting'; message = 'Copilot has not answered this item yet. Try again in a few minutes.'; reply = '' }
    }
    @{ status = 'mismatch'; message = "No answer in that chat carries this item's reference ($Ref), so none is used."; reply = '' }
}

function Receive-AddAnswer {
    <# "Check for the answer" (POST /api/add/fetch {inboxId}) for an Intake item that is waiting for
       Copilot. Needs the writer lease and an item of the active vault's Intake with status waiting.
       $ReadChat { param($ChatUrl) } reads that Copilot chat (all replies on the page, the chat opened
       in ObsidiNote's Copilot tab only when it is not already showing) and returns @{ state; text;
       busy; message }. Only the answer that carries the item's ref is used (Get-ChatAnswerFor); it is
       checked exactly like a live answer and the Add continues from it (Invoke-AddRequest -Resume;
       a new link's linking prompt is still sent live). Outcomes: the normal Add result, or status
       still-waiting | mismatch | invalid (nothing written; the item keeps waiting) | refused. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Store, [Parameter(Mandatory)][scriptblock]$Ask, [Parameter(Mandatory)][scriptblock]$ReadChat, [Parameter(Mandatory)][string]$InboxId, [hashtable]$Options = @{})
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = New-AddResult -Status 'refused' -Kind 'text'
    $r.inboxId = $InboxId
    $missing = Get-MissingStoreFunctions $Store
    if ($missing.Count) { $r.message = "The notebook connection is incomplete ($($missing -join ', '))."; return (Complete-AddResult $r $sw) }
    try { Invoke-Store $Store 'AssertWritable' | Out-Null } catch { $r.message = "Nothing was checked: $($_.Exception.Message)"; return (Complete-AddResult $r $sw) }
    try { $item = Invoke-Store $Store 'ReadInboxItem' @{ PageId = $InboxId } }
    catch { $r.message = "That item is not in the Intake of this vault ($($_.Exception.Message))."; return (Complete-AddResult $r $sw) }
    $r.kind = if ((Get-LkString $item 'kind') -eq 'link') { 'link' } else { 'text' }
    $r.text = Get-LkString $item 'text'
    $r.ref = Get-LkString $item 'ref'
    $status = Get-LkString $item 'status'
    $r.inbox = @{ pageId = $InboxId; status = $status }
    if ($status -ne 'waiting') { $r.message = "This item is not waiting for Copilot (its status is $(if ($status) { $status } else { 'unknown' }))."; return (Complete-AddResult $r $sw) }
    if (-not $r.ref) { $r.message = 'This item has no request reference, so no answer can be matched to it. Add it again.'; return (Complete-AddResult $r $sw) }
    try { $read = & $ReadChat (Get-LkString $item 'chatUrl') } catch { $read = @{ state = 'unavailable'; message = $_.Exception.Message } }
    $found = Get-ChatAnswerFor -Read $read -Ref $r.ref
    Write-AppLog info ingest 'Answer check' @{ found = $found.status; state = (Get-LkString $read 'state'); ms = [int]$sw.ElapsedMilliseconds }
    if ($found.status -ne 'found') {
        $r.status = $found.status
        $r.message = $found.message + $(if ($found.status -eq 'mismatch') { ' Nothing was written; the item still waits in your Intake.' } else { '' })
        return (Complete-AddResult $r $sw)
    }
    if ((Get-LkString $item 'requestKind') -in 'linkUpdate', 'linkSeen') {
        $add = Receive-UpdateAnswer -Store $Store -Ask $Ask -Item $item -InboxId $InboxId -Ref $r.ref -Reply $found.reply -Options $Options -Result $r
    } else {
        $add = Invoke-AddRequest -Request @{ text = $r.text; mode = 'add'; origin = [string](Get-LkProp $item 'origin' '') } -Store $Store -Ask $Ask -Options $Options -Resume @{ inboxPageId = $InboxId; ref = $r.ref; reply = $found.reply }
    }
    if ($add.status -eq 'failed') { $add.status = 'invalid' }
    if ($add.status -in 'invalid', 'mismatch') { $add.message = "$($add.message) Nothing was written; the item still waits in your Intake." }
    $add.inboxId = $InboxId
    $add.ref = $r.ref
    $add
}

function Remove-InboundLinks {
    <# After a page left the vault (Undo): every page in $Sources (@(@{ id }) from
       Get-IncomingSources) loses its link to $TargetId, in its own obsn.links Meta (the truth) and
       in its index record, so no edge to a page that is gone stays behind (AGENTS.md, Archive and
       delete). Only the Meta is written: no outline, never the body or "Your notes".
       Returns @{ count (pages changed); warnings }. Never throws. #>
    param($Store, $Index, [string]$TargetId, [object[]]$Sources = @())
    $pages = Get-IndexPageMap $Index
    $count = 0; $warn = @()
    foreach ($s in @($Sources | Where-Object { $_ })) {
        $sid = [string]$s['id']
        if (-not $sid -or $sid -eq $TargetId -or -not $pages.ContainsKey($sid)) { continue }
        $rec = $pages[$sid]
        try {
            $pageId = Get-LkString $rec 'pageId'
            if (-not $pageId) { throw 'it has no OneNote page' }
            $links = Get-OwnLinks -Store $Store -Rec $rec -PageId $pageId   # returns , @(...): assign as is
            $keep = @($links | Where-Object { $_['target'] -ne $TargetId })
            if ($keep.Count -ne @($links).Count) { Invoke-Store $Store 'UpdatePage' @{ PageId = $pageId; Meta = @{ links = $keep }; Outlines = @(); Title = $null } | Out-Null }
            Invoke-Store $Store 'IndexUpdatePage' @{ Page = @{ id = $sid; links = $keep } } | Out-Null
            $count++
        } catch { $warn += "Page $sid still links to the removed page: $($_.Exception.Message)" }
    }
    @{ count = $count; warnings = $warn }
}

function Update-DeletedAnchors {
    <# After a page left the vault (Undo): in the ObsidiNote-owned body outline of every page in
       $Sources (the pages that linked to it), a link to it becomes the plain text
       "(deleted: <title>)" (the store's RewriteBodyLinks: role body only, never "Your notes" or an
       outline without a role). Returns @{ count (pages whose body changed); warnings }. Never throws. #>
    param($Store, $Index, [string]$TargetId, [string]$TargetLink, [string]$Title, [object[]]$Sources = @())
    $count = 0; $warn = @()
    if (-not $TargetLink) { return @{ count = 0; warnings = @() } }
    $pages = Get-IndexPageMap $Index
    $text = "(deleted: $(if ($Title) { $Title } else { 'page' }))"
    foreach ($s in @($Sources | Where-Object { $_ })) {
        $sid = [string]$s['id']
        if (-not $sid -or $sid -eq $TargetId -or -not $pages.ContainsKey($sid)) { continue }
        $pageId = Get-LkString $pages[$sid] 'pageId'
        if (-not $pageId) { continue }
        try {
            $x = Invoke-Store $Store 'RewriteBodyLinks' @{ PageId = $pageId; TargetLink = $TargetLink; Text = $text }
            if ([int](Get-LkProp $x 'count' 0) -gt 0) { $count++ }
        } catch { $warn += "Page $sid still shows a link to the removed page in its text: $($_.Exception.Message)" }
    }
    @{ count = $count; warnings = $warn }
}

function Undo-AddRequest {
    <# Undo of an Add: the created page goes to OneNote's Deleted Pages (never a permanent delete),
       leaves the index, the "Linked from" lists of its targets are rewritten without it, the
       pages that link to it lose that link (Remove-InboundLinks; result field unlinked), and a link
       to it in such a page's own body outline becomes "(deleted: <title>)" (Update-DeletedAnchors;
       result field rewritten = pages whose body changed).
       $Undo: the result's undo record @{ id; pageId; targets }. Returns a JSON-ready result. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Store, [Parameter(Mandatory)]$Undo)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $id = Get-LkString $Undo 'id'
    $pageId = Get-LkString $Undo 'pageId'
    $targets = @(@(Get-LkProp $Undo 'targets' @()) | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $entry = Get-LkString $Undo 'entry'
    $r = [ordered]@{ status = 'failed'; message = ''; id = $id; backlinks = 0; unlinked = 0; rewritten = 0; warnings = @(); ms = 0 }
    try {
        Invoke-Store $Store 'AssertWritable' | Out-Null
        # One entry of a journal day page: only that entry leaves (the page itself when it was the only one).
        if ($entry) {
            $j = Undo-JournalEntry -Store $Store -Index (Invoke-Store $Store 'GetIndex') -Id $id -Entry $entry -Result $r
            if ($j) { $r.ms = [int]$sw.ElapsedMilliseconds; return $r }
        }
        $x = Invoke-PageRemoval -Store $Store -Id $id -PageId $pageId -Targets $targets
        $r.backlinks = $x.backlinks; $r.unlinked = $x.unlinked; $r.rewritten = $x.rewritten
        $r.warnings = @($x.warnings)
        $r.status = 'undone'
        $r.message = "Undone. The page is in OneNote's Deleted Pages for 60 days."
    } catch {
        $r.message = "Undo did not work: $($_.Exception.Message)"
    }
    $r.ms = [int]$sw.ElapsedMilliseconds
    Write-AppLog info ingest 'Undo finished' @{ status = $r.status; id = $id; backlinks = $r.backlinks; ms = $r.ms }
    $r
}

function Invoke-PageRemoval {
    <# The one way a page leaves the vault (Undo of an Add, Delete): the page goes to OneNote's Deleted
       Pages (never a permanent delete), leaves the index (Recently deleted keeps title, bucket and
       date), the "Linked from" lists of the pages it links to are written without it, the pages that
       link to it lose that link (Remove-InboundLinks) and a link to it in their own body outline
       becomes "(deleted: <title>)" (Update-DeletedAnchors). $Targets: the pages it links to; empty =
       from its index record. Returns @{ backlinks; unlinked; rewritten; warnings }. Throws when the
       page is not in the index or OneNote refuses the delete; later steps only add warnings. #>
    param($Store, [string]$Id, [string]$PageId = '', [string[]]$Targets = @())
    $idx = Invoke-Store $Store 'GetIndex'
    $rec = (Get-IndexPageMap $idx)[$Id]
    if (-not $rec) { throw "page $Id is not in the index" }
    $recPage = Get-LkString $rec 'pageId'
    if (-not $PageId) { $PageId = $recPage }
    if ($recPage -and $recPage -ne $PageId) { throw "page $Id does not match the page that was added" }
    if (-not $PageId) { throw "page $Id has no OneNote page" }
    $tg = @($Targets | Where-Object { $_ })
    if (-not $tg.Count) { $tg = @(@(Get-LkProp $rec 'links' @()) | Where-Object { $_ } | ForEach-Object { [string](Get-LkProp $_ 'target' (Get-LkProp $_ 't' '')) } | Where-Object { $_ }) }
    # The pages that link TO this page (later pages and "Link it" may point at it): taken from the
    # index before the page leaves it.
    $inbound = Get-IncomingSources -Index $idx -TargetId $Id -ExcludeId $Id
    $out = @{ backlinks = 0; unlinked = 0; rewritten = 0; warnings = @() }
    Invoke-Store $Store 'DeletePage' @{ PageId = $PageId } | Out-Null
    try { Invoke-Store $Store 'IndexRemovePage' @{ Id = $Id } | Out-Null }
    catch { $out.warnings = @($out.warnings) + "The index still lists the page; the next start removes it ($($_.Exception.Message))." }
    $bl = Update-Backlinks -Store $Store -Index $idx -Targets $tg -ExcludeId $Id
    $un = Remove-InboundLinks -Store $Store -Index $idx -TargetId $Id -Sources @($inbound)
    $rw = Update-DeletedAnchors -Store $Store -Index $idx -TargetId $Id -TargetLink (Get-LkString $rec 'link') -Title (Get-LkString $rec 'title') -Sources @($inbound)
    $out.backlinks = $bl.count; $out.unlinked = $un.count; $out.rewritten = $rw.count
    $out.warnings = @($out.warnings) + @($bl.warnings) + @($un.warnings) + @($rw.warnings)
    $out
}

# ---------------------------------------------------------------------------- archive, restore, delete
# FEASIBILITY.md "Archive and delete" (D-110). Archive is the default and reversible: the
# page moves to Archive/<bucket> and keeps its id, links and "Your notes"; obsn.status = archived and
# obsn.archivedFrom (its section) are written on the page and its index record. Restore moves it back.
# Delete goes to OneNote's Deleted Pages through Invoke-PageRemoval, as Undo does. Only ObsidiNote's own
# pages (those in Ingest's index); the window always asks first (the server's needsConfirm).

$script:RetireRefusal = @{
    notOurs  = 'It is not one of ObsidiNote''s pages in this vault. A page you made yourself is moved or deleted in OneNote.'
    archived = 'It is already archived.'
    notArch  = 'It is not archived.'
    noBucket = 'It is not in one of ObsidiNote''s type sections.'
}

function Get-RestoreSection {
    <# Where Restore puts an archived page: the section it was archived from without its rollover
       number ('Notes 2' -> 'Notes', 'Journal/2026 2' -> 'Journal/2026'; Get-TargetSection picks the
       rollover again), else its type's bucket. Throws when neither is known. #>
    param($Store, [string]$From, [string]$Type)
    $f = $From -replace ' [2-9][0-9]*$', ''
    $b = if ($f) { Get-BucketOfSection $f } else { '' }
    if ($b -and @('00 Index', '01 Intake', 'Archive') -notcontains $b) { return $f }
    if ($Type) { return [string](Invoke-Store $Store 'BucketForType' @{ Type = $Type }) }
    throw 'its original section is not known'
}

function Get-RetirePlanEntry {
    <# One page of Get-RetirePlan: @{ to; reason } (reason '' = it can be done). #>
    param($Store, [string]$Action, $Rec)
    $section = Get-LkString $Rec 'section'
    $archived = (Get-LkString $Rec 'status') -eq 'archived'
    if ($Action -eq 'delete') { return @{ to = ''; reason = '' } }
    if ($Action -eq 'restore') {
        if (-not $archived) { return @{ to = ''; reason = $script:RetireRefusal.notArch } }
        try { return @{ to = (Get-RestoreSection -Store $Store -From (Get-LkString $Rec 'archivedFrom') -Type (Get-LkString $Rec 'type')); reason = '' } }
        catch { return @{ to = ''; reason = "It cannot be put back: $($_.Exception.Message)." } }
    }
    if ($archived) { return @{ to = ''; reason = $script:RetireRefusal.archived } }
    $b = if ($section) { Get-BucketOfSection $section } else { '' }
    if (-not $b -or @('00 Index', '01 Intake', 'Archive') -contains $b) { return @{ to = ''; reason = $script:RetireRefusal.noBucket } }
    @{ to = (Get-ArchiveSectionName $section); reason = '' }
}

function Get-RetirePlan {
    <# What Archive, Restore or Delete would do to pages $Ids of the active vault; nothing is written.
       Returns @{ pages = @(@{ id; title; section; to; inbound }); refused = @(@{ id; title; reason }) }:
       to = the section the page goes to ('' for delete); inbound = how many other pages link to it. #>
    param([Parameter(Mandatory)]$Store, [ValidateSet('archive', 'restore', 'delete')][string]$Action, [string[]]$Ids = @())
    $idx = Invoke-Store $Store 'GetIndex'
    $pages = Get-IndexPageMap $idx
    $ok = New-Object System.Collections.Generic.List[object]
    $no = New-Object System.Collections.Generic.List[object]
    foreach ($id in @($Ids | Where-Object { $_ } | Select-Object -Unique)) {
        if (-not $pages.ContainsKey($id)) { $no.Add([ordered]@{ id = $id; title = ''; reason = $script:RetireRefusal.notOurs }); continue }
        $rec = $pages[$id]
        $title = Get-LkString $rec 'title'
        $e = Get-RetirePlanEntry -Store $Store -Action $Action -Rec $rec
        if ($e.reason) { $no.Add([ordered]@{ id = $id; title = $title; reason = $e.reason }); continue }
        # Assigned as is: Get-IncomingSources returns its list with ',' and @() made this always 1
        # (found by tests/CommaReturn.Tests.ps1, 2026-11-18).
        $in = (Get-IncomingSources -Index $idx -TargetId $id -ExcludeId $id).Count
        $ok.Add([ordered]@{ id = $id; title = $title; section = (Get-LkString $rec 'section'); to = $e.to; inbound = $in })
    }
    @{ pages = @($ok.ToArray()); refused = @($no.ToArray()) }
}

function Set-PageArchived {
    <# Moves page $Id to section $To (the store's MovePage: OneNote gives it a new hierarchy id and
       link, and the links to it in the text of the pages that link to it are pointed at the new one)
       and writes the archive mark (-Archive: status archived, archivedFrom = $From) or clears it.
       Returns @{ targets (the ids of the pages it links to: their "Linked from" holds its old link);
       relinked (pages whose text now links to the new place); warnings }. Throws when the move or the
       mark fails. #>
    param($Store, [string]$Id, [string]$To, [string]$From, [switch]$Archive)
    $meta = if ($Archive) { @{ status = 'archived'; archivedFrom = $From } } else { @{ status = ''; archivedFrom = '' } }
    # The mark rides with the move, so the store reads the page's new link after its last write (the
    # link read right after the move did not open the page on the target machine, 2026-11-17). A
    # store whose MovePage takes no Meta (marked not set) gets the mark in a write of its own.
    $m = Invoke-Store $Store 'MovePage' @{ Id = $Id; Bucket = $To; Type = ''; Meta = $meta }
    $pageId = [string](Get-LkProp $m 'pageId' '')
    if (-not (Get-LkProp $m 'marked' $false)) { Invoke-Store $Store 'UpdatePage' @{ PageId = $pageId; Meta = $meta; Outlines = @(); Title = $null } | Out-Null }
    Invoke-Store $Store 'IndexUpdatePage' @{ Page = (@{ id = $Id } + $meta) } | Out-Null
    $rec = (Get-IndexPageMap (Invoke-Store $Store 'GetIndex'))[$Id]
    @{
        targets  = @(@(Get-LkProp $rec 'links' @()) | ForEach-Object { [string](Get-LkProp $_ 'target' '') } | Where-Object { $_ })
        relinked = [int](Get-LkProp $m 'relinked' 0)
        warnings = @(@(Get-LkProp $m 'warnings' @()) | Where-Object { $_ })
    }
}

function Invoke-PageRetire {
    <# Archive, Restore or Delete pages of the active vault after the person confirmed. Pages the plan
       refuses are listed and never touched; one page that fails does not stop the others. A moved page
       gets a new OneNote link, so the "Linked from" lists of the pages it links to are written again.
       Returns @{ status = done | partial | invalid | refused | failed; message; action;
       done = @(@{ id; title; to }); refused = @(@{ id; title; reason }); failed = @(@{ id; title; error });
       warnings; ms }. Never throws. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Store, [ValidateSet('archive', 'restore', 'delete')][string]$Action, [string[]]$Ids = @())
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = [ordered]@{ status = 'failed'; message = ''; action = $Action; done = @(); refused = @(); failed = @(); relinked = 0; warnings = @(); ms = 0 }
    try { $r = Invoke-PageRetireWrite -Store $Store -Action $Action -Ids $Ids -Result $r }
    catch { $r.status = 'failed'; $r.message = "Nothing more was changed: $($_.Exception.Message)" }
    $r.ms = [int]$sw.ElapsedMilliseconds
    Write-AppLog info ingest 'Retire finished' @{ action = $Action; status = $r.status; done = @($r.done).Count; refused = @($r.refused).Count; failed = @($r.failed).Count; ms = $r.ms }
    $r
}

function Invoke-PageRetireWrite {
    param($Store, [string]$Action, [string[]]$Ids, $Result)
    $r = $Result
    try { Invoke-Store $Store 'AssertWritable' | Out-Null } catch { $r.status = 'refused'; $r.message = "Nothing was changed: $($_.Exception.Message)"; return $r }
    $plan = Get-RetirePlan -Store $Store -Action $Action -Ids $Ids
    $r.refused = @($plan.refused)
    if (-not @($plan.pages).Count) {
        $r.status = 'invalid'
        $r.message = if (@($plan.refused).Count) { "Nothing was changed: $(@($plan.refused)[0].reason)" } else { 'Choose at least one page.' }
        return $r
    }
    $done = New-Object System.Collections.Generic.List[object]
    $failed = New-Object System.Collections.Generic.List[object]
    $targets = New-Object System.Collections.Generic.List[string]
    foreach ($p in @($plan.pages)) {
        try {
            if ($Action -eq 'delete') { $x = Invoke-PageRemoval -Store $Store -Id $p.id; $r.warnings = @($r.warnings) + @($x.warnings) }
            else {
                $mv = Set-PageArchived -Store $Store -Id $p.id -To $p.to -From $p.section -Archive:($Action -eq 'archive')
                foreach ($t in @($mv.targets)) { if ($t -and -not $targets.Contains($t)) { $targets.Add($t) } }
                $r.relinked = [int]$r.relinked + $mv.relinked
                $r.warnings = @($r.warnings) + @($mv.warnings)
            }
            $done.Add([ordered]@{ id = $p.id; title = $p.title; to = $p.to })
        } catch { $failed.Add([ordered]@{ id = $p.id; title = $p.title; error = $_.Exception.Message }) }
    }
    if ($targets.Count) {
        $idx = Invoke-Store $Store 'GetIndex'
        $live = Get-IndexPageMap $idx
        $bl = Update-Backlinks -Store $Store -Index $idx -Targets @($targets | Where-Object { $live.ContainsKey($_) })
        $r.warnings = @($r.warnings) + @($bl.warnings)
    }
    $r.done = @($done.ToArray()); $r.failed = @($failed.ToArray())
    $r.status = if (-not $done.Count) { 'failed' } elseif ($failed.Count) { 'partial' } else { 'done' }
    $r.message = Get-RetireMessage -Action $Action -Done @($r.done) -Failed $failed.Count
    $r
}

function Get-RetireMessage {
    <# The one line the window shows after Archive, Restore or Delete. #>
    param([string]$Action, [object[]]$Done = @(), [int]$Failed = 0)
    $n = @($Done).Count
    $what = if ($n -eq 1) { [string]$Done[0].title } else { "$n pages" }
    $line = switch ($Action) {
        'archive' { "Archived: $what. Restore brings $(if ($n -eq 1) { 'it' } else { 'them' }) back." }
        'restore' { "Restored: $what." }
        default { "Deleted: $what. OneNote keeps deleted pages in its Deleted Pages for 60 days." }
    }
    if (-not $n) { $line = 'Nothing was changed.' }
    if ($Failed) { $line += " $Failed page(s) could not be changed." }
    $line
}

function Get-OutlineText {
    param($Page, [string]$Role)
    foreach ($o in @(Get-LkProp $Page 'outlines' @())) {
        if ([string](Get-LkProp $o 'role' '') -eq $Role) { return [string](Get-LkProp $o 'text' '') }
    }
    ''
}

function Update-LinkSummary {
    <# Update of a link page (button, or the same link pasted again with -SeenAgain).
       Copilot reads the source again; nothing changed -> only the date ('unchanged'); source gone
       -> the old summary stays, marked could not be updated ('could-not-update'); the summary
       outline edited by hand and no -Decision -> 'needs-confirmation' with the proposed summary
       (pass it back as -Proposed with -Decision replace|keep; Copilot is not asked again).
       On replace the previous summary goes to Earlier summaries (last 3), linking runs again on
       the new text (new links added, links it no longer proposes listed for review, never
       removed) and "Your notes" is never written. Returns an Add result (kind 'link'). #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Store,
        [Parameter(Mandatory)][scriptblock]$Ask,
        [Parameter(Mandatory)][string]$Id,
        [ValidateSet('', 'replace', 'keep')][string]$Decision = '',
        $Proposed = $null,
        [switch]$SeenAgain,
        [hashtable]$Options = @{},
        # @{ ref; reply }: the answer "Check for the answer" found for a waiting update (not asked again).
        [hashtable]$Resume = $null
    )
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = New-AddResult -Status 'failed' -Kind 'link'
    try { Invoke-Store $Store 'AssertWritable' | Out-Null } catch { $r.message = "Nothing was updated: $($_.Exception.Message)"; return (Complete-AddResult $r $sw) }
    try { $r = Invoke-LinkUpdate -Store $Store -Ask $Ask -Id $Id -Decision $Decision -Proposed $Proposed -SeenAgain:$SeenAgain -Options $Options -Result $r -Resume $Resume }
    catch { $r.status = 'failed'; $r.message = "The update stopped: $($_.Exception.Message)" }
    Complete-AddResult $r $sw
}

function Set-UpdateWaiting {
    <# A link update whose answer did not come in time (Copilot left running): an Intake item
       "Update: <title>" with the link, the request reference and requestKind linkUpdate (button) or
       linkSeen (the link pasted again) becomes 'waiting', so "Check for the answer" can finish the
       update later. The page itself is not touched. #>
    param($Store, $Result, [string]$Url, [string]$Title, [string]$Ref, [switch]$SeenAgain, $Answer, [datetime]$Now)
    $kind = if ($SeenAgain) { 'linkSeen' } else { 'linkUpdate' }
    $t = Get-InboxTitle ('Update: ' + $(if ($Title) { $Title } else { $Url }))
    $inbox = Get-StepInbox -Store $Store -Resume $null -Title $t -Text $Url -Kind 'link' -Ref $Ref -RequestKind $kind
    if ($inbox -is [string]) { $Result.message = "Copilot did not answer in time. $inbox"; return $Result }
    Set-InboxWaiting $Store $inbox $Ref $kind $Answer $Result $Now
}

function Receive-UpdateAnswer {
    <# "Check for the answer" for a waiting link update (requestKind linkUpdate|linkSeen): the update
       runs again from the answer found in the chat (Update-LinkSummary -Resume); when it is used, the
       Intake item is marked filed with the page's id. #>
    param($Store, [scriptblock]$Ask, $Item, [string]$InboxId, [string]$Ref, [string]$Reply, [hashtable]$Options, $Result)
    $r = $Result
    $norm = [string](Invoke-Store $Store 'NormalizeUrl' @{ Url = $r.text })
    $existing = Invoke-Store $Store 'FindPageByUrl' @{ Url = $norm }
    $id = [string](Get-LkProp $existing 'id' '')
    if (-not $id) { $r.status = 'invalid'; $r.message = 'The page for this link is no longer in the index, so the answer is not used. Nothing was written; the item still waits in your Intake.'; return $r }
    $up = Update-LinkSummary -Store $Store -Ask $Ask -Id $id -SeenAgain:((Get-LkString $Item 'requestKind') -eq 'linkSeen') -Options $Options -Resume @{ ref = $Ref; reply = $Reply }
    if ($up.status -in 'updated', 'unchanged', 'kept', 'could-not-update', 'needs-confirmation') {
        try { Invoke-Store $Store 'SetInboxStatus' @{ PageId = $InboxId; Status = 'linked'; Reason = ''; Id = $id } | Out-Null; $up.inbox = @{ pageId = $InboxId; status = 'linked' } }
        catch { $up.warnings = @($up.warnings) + "The Intake item was not marked as filed: $($_.Exception.Message)" }
    }
    $up
}

function Invoke-LinkUpdate {
    param($Store, [scriptblock]$Ask, [string]$Id, [string]$Decision, $Proposed, [switch]$SeenAgain, [hashtable]$Options, $Result, $Resume = $null)
    $r = $Result
    $now = Get-IngestNow $Options
    $today = $now.ToString('yyyy-MM-dd')
    $idx = Invoke-Store $Store 'GetIndex'
    $rec = (Get-IndexPageMap $idx)[$Id]
    if (-not $rec) { $r.message = "Page $Id is not in the index."; return $r }
    $pageId = Get-LkString $rec 'pageId'
    $pg = Invoke-Store $Store 'ReadPage' @{ PageId = $pageId }
    $meta = Get-LkProp $pg 'meta' @{}
    $url = Get-LkString $meta 'url'
    if (-not $url) { $url = Get-LkString $rec 'url' }
    if (-not $url) { $r.message = "Page $Id is not a link page."; return $r }
    $type = Get-LkString $meta 'type'
    if (-not $type) { $type = Get-LkString $rec 'type' }
    $bucket = [string](Invoke-Store $Store 'LinkBucket' @{ Url = $url })
    $old = ConvertTo-SummaryRecord (ConvertFrom-LkJson (Get-LkString $meta 'linkSummary'))
    $oldAt = Get-LkString $meta 'summarizedAt'
    $history = @(ConvertFrom-LkJson (Get-LkString $meta 'history') @())
    $seenAt = if ($SeenAgain) { $today } else { Get-LkString $meta 'seenAt' }
    $outlineText = Get-OutlineText $pg 'summary'
    $edited = Test-SummaryEdited -OutlineText $outlineText -StoredHash (Get-LkString $meta 'summaryHash')
    $view = @{ id = $Id; type = $type; bucket = (Get-LkString $rec 'section'); section = (Get-LkString $rec 'section'); title = (Get-LkString $rec 'title'); link = (Get-LkString $rec 'link'); url = $url; topics = @(Get-LkProp $rec 'topics' @()) }
    $vault = [string](Invoke-Store $Store 'VaultName')
    $r.text = $url
    $r.page = Get-PageView -Page $view -Vault $vault
    $r.update = [ordered]@{ old = $old; new = $null; diff = $null; oldAt = $oldAt; newAt = ''; review = @() }

    if ($null -ne $Proposed) {
        $new = ConvertTo-SummaryRecord $Proposed
        if (-not $new -or -not $new.title -or -not $new.summary) { $r.message = 'The proposed summary is incomplete.'; return $r }
    } else {
        $ref = if ($Resume) { [string]$Resume['ref'] } else { New-RequestRef }
        $ans = Get-StepAnswer -Ask $Ask -Prompt (New-LinkSummaryPrompt -Url $url -Bucket $bucket -Today $now -Ref $ref -SourceText ([string](Get-IngestOption $Options 'SourceText' ''))) -Resume $Resume
        $r.timings.copilotMs += $ans.ms
        if ($ans['pending']) { return (Set-UpdateWaiting -Store $Store -Result $r -Url $url -Title $view.title -Ref $ref -SeenAgain:$SeenAgain -Answer $ans -Now $now) }
        if (-not $ans.ok) { $r.message = $ans.error; return $r }
        $json = Get-ReplyJson $ans.text
        if (-not $json.ok) { $r.message = $json.error; return $r }
        $rc = Test-ReplyRef -Reply $json.value -Ref $ref -Required:([bool]$Resume)
        if ($rc.ok -and $Resume) {
            # An answer read from the chat later must be about this page's link.
            $src = Get-LkString $json.value 'source'
            $srcNorm = if ($src) { [string](Invoke-Store $Store 'NormalizeUrl' @{ Url = $src }) } else { '' }
            if ($srcNorm -ne [string](Invoke-Store $Store 'NormalizeUrl' @{ Url = $url })) { $rc = @{ ok = $false; error = "The answer is about another link than this page's link." } }
        }
        if (-not $rc.ok) { $r.message = $rc.error; if ($Resume) { $r.status = 'mismatch' }; return $r }
        $sum = ConvertTo-LinkSummary -Reply $json.value -Bucket $bucket
        if (-not $sum.ok) { $r.message = $sum.error; return $r }
        if (-not $sum.readable) {
            $why = if ($sum.problem -eq 'no-access') { 'no access' } elseif ($sum.problem -eq 'not-found') { 'not found' } else { 'the source could not be read' }
            $cs = "Could not be updated on ${today}: $why."
            Invoke-Store $Store 'UpdatePage' @{ PageId = $pageId; Meta = @{ checkStatus = $cs; seenAt = $seenAt }; Outlines = @(@{ role = 'checked'; lines = (New-LinkCheckedLines -SummarizedAt $oldAt -CheckStatus $cs -History $history -SeenAt $seenAt) }); Title = $null } | Out-Null
            $r.status = 'could-not-update'
            $r.message = "$cs The earlier summary stays."
            return $r
        }
        $new = $sum.summary
    }
    $diff = if ($old) { Compare-LinkSummary -Old $old -New $new } else { @{ changed = $true; factsAdded = @($new.keyFacts); factsRemoved = @() } }
    $r.update.new = $new
    $r.update.diff = $diff

    if (-not $diff.changed -or $Decision -eq 'keep') {
        $at = if ($Decision -eq 'keep') { $oldAt } else { $today }
        $cs = if ($Decision -eq 'keep') { "Checked on ${today}: your edited summary was kept." } else { '' }
        Invoke-Store $Store 'UpdatePage' @{ PageId = $pageId; Meta = @{ summarizedAt = $at; checkStatus = $cs; seenAt = $seenAt }; Outlines = @(@{ role = 'checked'; lines = (New-LinkCheckedLines -SummarizedAt $at -CheckStatus $cs -History $history -SeenAt $seenAt) }); Title = $null } | Out-Null
        if ($Decision -eq 'keep') { $r.status = 'kept'; $r.message = 'Your edited summary was kept.' }
        else { $r.status = 'unchanged'; $r.message = "No changes since $(if ($oldAt) { $oldAt } else { 'the last check' })." }
        $r.update.newAt = $at
        return $r
    }

    if ($edited -and -not $Decision) {
        $r.status = 'needs-confirmation'
        $r.message = 'You edited the summary on this page. Replace it with the new summary?'
        $r.confirm = [ordered]@{
            id = $Id
            question = 'You edited the summary on this page. Replace it with the new summary?'
            detail = 'Your text moves to Earlier summaries on the page, marked as edited by you. Your notes are not touched.'
            options = @('replace', 'keep')
            editedText = $outlineText
            proposed = $new
        }
        return $r
    }

    # Replace.
    $prev = if ($edited) { @{ summary = ($outlineText -replace '\s+', ' ').Trim(); keyFacts = @() } } elseif ($old) { $old } else { $null }
    if ($prev) { $history = Add-SummaryHistory -History $history -Previous $prev -At $oldAt -Edited:$edited }

    $existingLinks = @(@(Get-LkProp $rec 'links' @()) | ForEach-Object { @{ target = [string](Get-LkProp $_ 'target' (Get-LkProp $_ 't' '')); strength = [int](Get-LkProp $_ 'strength' (Get-LkProp $_ 's' 1)); why = [string](Get-LkProp $_ 'why' (Get-LkProp $_ 'w' '')) } } | Where-Object { $_['target'] })
    $existingTargets = @($existingLinks | ForEach-Object { $_['target'] })
    $newLinks = @(); $review = @(); $topics = @(@(Get-LkProp $rec 'topics' @()) | Where-Object { $_ }); $newTopics = @()
    $rl = Invoke-Relink -Index $idx -Text (Get-LinkSummaryText $new) -Type $type -SelfId $Id -Store $Store -Ask $Ask -Options $Options -Now $now
    $r.timings.copilotMs += $rl.ms
    $proposedLinks = @()
    if ($rl.ok) {
        $proposedLinks = @($rl.v.value.links)
        $r.dropped = @($rl.v.dropped)
        $newLinks = @($proposedLinks | Where-Object { $existingTargets -notcontains $_['target'] })
        $propTargets = @($proposedLinks | ForEach-Object { $_['target'] })
        $pages = Get-IndexPageMap $idx
        $review = @(foreach ($t in $existingTargets) {
            if ($propTargets -contains $t) { continue }
            $p = if ($pages.ContainsKey($t)) { $pages[$t] } else { $null }
            [ordered]@{ target = $t; title = [string](Get-LkProp $p 'title' ''); link = [string](Get-LkProp $p 'link' ''); reason = 'no longer proposed for the new summary' }
        })
        foreach ($t in @($rl.v.value.topics)) { if ($topics -notcontains $t['path']) { $topics += $t['path']; $newTopics += $t } }
        if ($rl.sl) { $r.related = Get-RelatedPages -Shortlist $rl.sl -Links $proposedLinks -Count (Get-IngestOption $Options 'RelatedCount' 3) }
    } else {
        $r.warnings = @($r.warnings) + "Linking was not run again ($($rl.error)); the existing links stay."
    }

    $t1 = [Diagnostics.Stopwatch]::StartNew()
    $lines = Add-AnchorLinks -Lines (New-LinkSummaryLines -Url $url -Summary $new -Today $now) -Links $proposedLinks
    $merged = @($existingLinks) + @($newLinks | ForEach-Object { @{ target = $_['target']; strength = $_['strength']; why = $_['why'] } })
    $oneLine = if ($rl.ok -and $rl.v.value.summary) { $rl.v.value.summary } else { Limit-Sentence $new.summary }
    $meta2 = @{
        title = $new.title; summary = $oneLine; kind = $new.kind; summarizedAt = $today; seenAt = $seenAt; checkStatus = ''
        linkSummary = (ConvertTo-LkJson $new); summaryHash = (Get-SummaryHash (Get-LinesPlainText $lines)); history = (ConvertTo-LkJson @($history))
        links = $merged; topics = $topics
    }
    Invoke-Store $Store 'UpdatePage' @{ PageId = $pageId; Meta = $meta2; Outlines = @(@{ role = 'summary'; lines = $lines }, @{ role = 'checked'; lines = (New-LinkCheckedLines -SummarizedAt $today -History $history -SeenAt $seenAt) }); Title = $new.title } | Out-Null
    $newTargets = @($newLinks | ForEach-Object { [string]$_['target'] })
    $bl = Update-Backlinks -Store $Store -Index $idx -Targets $newTargets -ExcludeId $Id -Add @{ id = $Id; title = $new.title; link = (Get-LkString $rec 'link') }
    $r.backlinks = $bl.count
    $r.warnings = @($r.warnings) + @($bl.warnings)
    $r.timings.writeMs = [int]$t1.ElapsedMilliseconds

    $t2 = [Diagnostics.Stopwatch]::StartNew()
    $full = @{ id = $Id; pageId = $pageId; link = (Get-LkString $rec 'link'); section = (Get-LkString $rec 'section'); type = $type; title = $new.title; summary = $oneLine; topics = $topics; aliases = @(Get-LkProp $rec 'aliases' @()); links = $merged; url = $url; host = (Get-UrlHostName $url); kind = $new.kind; summarizedAt = $today }
    try { Invoke-Store $Store 'IndexUpdatePage' @{ Page = $full } | Out-Null }
    catch { $r.warnings = @($r.warnings) + "The index was not updated; the next start reads the page again ($($_.Exception.Message))." }
    $r.timings.indexMs = [int]$t2.ElapsedMilliseconds

    $view.title = $new.title; $view.topics = $topics
    $r.page = Get-PageView -Page $view -Vault $vault
    $newPaths = @($newTopics | ForEach-Object { $_['path'] })
    $chipTopics = @($topics | ForEach-Object { @{ path = [string]$_; isNew = ($newPaths -contains $_) } })
    $r.chips = Get-Chips -Type $type -Aliases @(Get-LkProp $rec 'aliases' @()) -Topics $chipTopics
    $r.links = ConvertTo-LinkResult $newLinks
    $r.status = 'updated'
    $r.message = "Updated: $($new.title)"
    $r.update.newAt = $today
    $r.update.review = @($review)
    $r
}

$script:LinkItWhy = 'Linked by you (mentioned in the text)'
# A link the person made is "related" (2), not "loose" (1): their own decision, drawn as such on the
# map (D-025). Links written with 1 before are raised by lib/Upgrade.psm1 link-strength.
$script:LinkItStrength = 2

function Test-PagesLinked {
    <# True when $A links to $B or $B to $A: the page records' links or an index edge. #>
    param($Index, [string]$A, [string]$B)
    $pages = Get-IndexPageMap $Index
    foreach ($pair in @(@($A, $B), @($B, $A))) {
        $p = $pages[$pair[0]]
        foreach ($l in @(Get-LkProp $p 'links' @())) {
            if ([string](Get-LkProp $l 'target' (Get-LkProp $l 't' '')) -eq $pair[1]) { return $true }
        }
    }
    foreach ($e in @(Get-LkProp $Index 'edges' @())) {
        $f = [string](Get-LkProp $e 'from' ''); $t = [string](Get-LkProp $e 'to' '')
        if (($f -eq $A -and $t -eq $B) -or ($f -eq $B -and $t -eq $A)) { return $true }
    }
    $false
}

function Add-PageLink {
    <# "Link it": the person links page $From to page $To (both of the active vault; a mention the
       graph found, no Copilot). Writes the link (strength 2, why "Linked by you ...") into the from
       page's own obsn.links Meta (the page's Meta wins over the index record), rewrites the to page's
       "Linked from" outline, and updates the from page's index record, which regenerates only the
       affected Index pages. No other outline is written; never "Your notes".
       Returns @{ status = linked | already-linked | refused | not-found | invalid | failed; message;
       from; to; backlinks; warnings; ms }. refused = read only (no writer lease). Never throws. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Store, [AllowEmptyString()][string]$From = '', [AllowEmptyString()][string]$To = '')
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = [ordered]@{ status = 'failed'; message = ''; from = $From; to = $To; backlinks = 0; warnings = @(); ms = 0 }
    try {
        if (-not $From -or -not $To) { $r.status = 'invalid'; $r.message = 'Both pages are needed.' }
        elseif ($From -eq $To) { $r.status = 'invalid'; $r.message = 'A page cannot be linked to itself.' }
        else { $r = Invoke-PageLinkWrite -Store $Store -From $From -To $To -Result $r }
    } catch {
        $r.status = 'failed'
        $r.message = "The link was not added: $($_.Exception.Message)"
    }
    $r.ms = [int]$sw.ElapsedMilliseconds
    Write-AppLog info ingest 'Link it finished' @{ status = $r.status; from = $From; to = $To; backlinks = $r.backlinks; ms = $r.ms }
    $r
}

function Invoke-PageLinkWrite {
    param($Store, [string]$From, [string]$To, $Result)
    $r = $Result
    try { Invoke-Store $Store 'AssertWritable' | Out-Null } catch { $r.status = 'refused'; $r.message = "Nothing was linked: $($_.Exception.Message)"; return $r }
    $idx = Invoke-Store $Store 'GetIndex'
    $pages = Get-IndexPageMap $idx
    foreach ($id in @($From, $To)) {
        if (-not $pages.ContainsKey($id)) { $r.status = 'not-found'; $r.message = "Page $id is not in this vault's index."; return $r }
    }
    if (Test-PagesLinked -Index $idx -A $From -B $To) { $r.status = 'already-linked'; $r.message = 'These pages are linked already.'; return $r }
    $rec = $pages[$From]
    $pageId = Get-LkString $rec 'pageId'
    if (-not $pageId) { throw "page $From has no OneNote page" }

    $links = Get-OwnLinks -Store $Store -Rec $rec -PageId $pageId   # returns , @(...): assign as is
    if (@($links | Where-Object { $_['target'] -eq $To }).Count) { $r.status = 'already-linked'; $r.message = 'These pages are linked already.'; return $r }
    $merged = @($links) + @(@{ target = $To; strength = $script:LinkItStrength; why = $script:LinkItWhy })

    Invoke-Store $Store 'UpdatePage' @{ PageId = $pageId; Meta = @{ links = $merged }; Outlines = @(); Title = $null } | Out-Null
    $bl = Update-Backlinks -Store $Store -Index $idx -Targets @($To) -ExcludeId '' -Add @{ id = $From; title = (Get-LkString $rec 'title'); link = (Get-LkString $rec 'link') }
    $r.backlinks = $bl.count
    $r.warnings = @($r.warnings) + @($bl.warnings)
    try { Invoke-Store $Store 'IndexUpdatePage' @{ Page = @{ id = $From; links = $merged } } | Out-Null }
    catch { $r.warnings = @($r.warnings) + "The index was not updated; the next start reads the page again ($($_.Exception.Message))." }
    $r.status = 'linked'
    $r.message = "Linked: $(Get-LkString $rec 'title') -> $(Get-LkString $pages[$To] 'title')"
    $r
}

function Get-OwnLinks {
    <# A page's own links as @(@{ target; strength; why }): its obsn.links Meta (the truth; the index
       mirrors it), else the index record's. #>
    param($Store, $Rec, [string]$PageId)
    $pg = Invoke-Store $Store 'ReadPage' @{ PageId = $PageId }
    $metaLinks = @(Get-LkProp (Get-LkProp $pg 'meta' @{}) 'links' @())
    $src = if ($metaLinks.Count) { $metaLinks } else { @(Get-LkProp $Rec 'links' @()) }
    , @(@($src) | Where-Object { $_ } | ForEach-Object { @{ target = [string](Get-LkProp $_ 'target' (Get-LkProp $_ 't' '')); strength = [int](Get-LkProp $_ 'strength' (Get-LkProp $_ 's' 1)); why = [string](Get-LkProp $_ 'why' (Get-LkProp $_ 'w' '')) } } | Where-Object { $_['target'] })
}

function Test-WeakLinkIt {
    <# True when a link list holds a "Link it" link below today's strength (written before 2026-11-14). Pure. #>
    param([object[]]$Links)
    foreach ($l in @($Links)) {
        if (-not $l) { continue }
        $why = [string](Get-LkProp $l 'why' (Get-LkProp $l 'w' ''))
        $s = [int](Get-LkProp $l 'strength' (Get-LkProp $l 's' 1))
        if ($why -eq $script:LinkItWhy -and $s -lt $script:LinkItStrength) { return $true }
    }
    $false
}

function Update-LinkItStrength {
    <# Upgrade step link-strength: raises page $Id's "Link it" links to today's strength in its own
       obsn.links Meta and its index record (no outline is written). Returns @{ changed = <links> }.
       Throws on a store error (the caller counts it). #>
    param([Parameter(Mandatory)]$Store, [Parameter(Mandatory)][string]$Id)
    $rec = (Get-IndexPageMap (Invoke-Store $Store 'GetIndex'))[$Id]
    $pageId = if ($rec) { Get-LkString $rec 'pageId' } else { '' }
    if (-not $pageId) { return @{ changed = 0 } }
    $links = Get-OwnLinks -Store $Store -Rec $rec -PageId $pageId   # returns , @(...): assign as is
    $n = 0
    foreach ($l in $links) {
        if ($l['why'] -eq $script:LinkItWhy -and $l['strength'] -lt $script:LinkItStrength) { $l['strength'] = $script:LinkItStrength; $n++ }
    }
    if ($n) {
        Invoke-Store $Store 'UpdatePage' @{ PageId = $pageId; Meta = @{ links = $links }; Outlines = @(); Title = $null } | Out-Null
        Invoke-Store $Store 'IndexUpdatePage' @{ Page = @{ id = $Id; links = $links } } | Out-Null
    } elseif (Test-WeakLinkIt -Links @(Get-LkProp $rec 'links' @())) {
        # The page is already right but its index record is not (an earlier index write failed):
        # the plan is made from the index, so mirror the page into it, or this step returns every start.
        Invoke-Store $Store 'IndexUpdatePage' @{ Page = @{ id = $Id; links = $links } } | Out-Null
        $n = @(@(Get-LkProp $rec 'links' @()) | Where-Object { $_ -and (Test-WeakLinkIt -Links @($_)) }).Count
    }
    @{ changed = $n }
}

# ---------------------------------------------------------------------------- edit a page (D-007)

$script:EditFields = @('title', 'type', 'topics', 'aliases', 'summary', 'url', 'links', 'origin', 'tags', 'text', 'textWas')

function Test-EditText([string]$Text, [int]$Max) { $Text.Length -le $Max -and $Text -notmatch '[\x00-\x08\x0b\x0c\x0e-\x1f]' }

function Get-MoveRefusal {
    <# Why an edit may not move page $Rec to another section ('' = it may). An archived page stays in
       the Archive until Restore; a link page's section follows its address, never a chosen type. #>
    param($Rec, [string]$What, [string[]]$Types = @())
    if ((Get-LkString $Rec 'status') -eq 'archived') { return "This page is archived. Restore it first, then change its $What." }
    if ($What -eq 'type' -and @($Types | Where-Object { $_ -like 'link-*' }).Count) { return 'A link page''s section comes from its address: change the address, or pick a type that is not a link.' }
    ''
}

function Get-EditPlan {
    <# Validates the asked changes of page $Rec against the index; nothing is written. Returns
       @{ ok; message; changes (only fields that differ, normalised) }. Pure apart from store reads. #>
    param($Store, $Rec, $Pages, [hashtable]$Ask)
    $ch = @{}
    $fail = { param($m) @{ ok = $false; message = $m; changes = @{} } }
    if ($Ask.ContainsKey('title')) {
        $t = ([string]$Ask.title).Trim()
        if (-not $t -or -not (Test-EditText $t 200) -or $t -match '[\r\n]') { return (& $fail 'The title must be one line of 1 to 200 characters.') }
        if ($t -cne (Get-LkString $Rec 'title')) { $ch.title = $t }
    }
    if ($Ask.ContainsKey('type')) {
        $ty = ([string]$Ask.type).Trim()
        if (@(Invoke-Store $Store 'TypeList') -notcontains $ty) { return (& $fail "'$ty' is not one of ObsidiNote's page types.") }
        $cur = Get-LkString $Rec 'type'
        if ($ty -ne $cur) {
            $b1 = [string](Invoke-Store $Store 'BucketForType' @{ Type = $cur }); $b2 = [string](Invoke-Store $Store 'BucketForType' @{ Type = $ty })
            if ($b1 -ne $b2) {
                $why = Get-MoveRefusal -Rec $Rec -What 'type' -Types @($cur, $ty)
                if ($why) { return (& $fail $why) }
                $ch.moveTo = $b2
            }
            $ch.type = $ty
        }
    }
    if ($Ask.ContainsKey('topics')) {
        $tp = @(@($Ask.topics) | ForEach-Object { ((([string]$_) -split '/' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join '/') } | Where-Object { $_ } | Select-Object -Unique)
        foreach ($p in $tp) { if (-not (Test-EditText $p 300) -or @($p.Split('/')).Count -gt 6) { return (& $fail "Topic path '$p' is too long.") } }
        if (($tp -join '|') -ne (@(Get-LkProp $Rec 'topics' @()) -join '|')) { $ch.topics = $tp }
    }
    if ($Ask.ContainsKey('aliases')) {
        $al = @(@($Ask.aliases) | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Select-Object -Unique)
        if ($al.Count -gt 20 -or @($al | Where-Object { -not (Test-EditText $_ 120) }).Count) { return (& $fail 'At most 20 aliases of up to 120 characters.') }
        if (($al -join '|') -ne (@(Get-LkProp $Rec 'aliases' @()) -join '|')) { $ch.aliases = $al }
    }
    if ($Ask.ContainsKey('tags')) {
        # Set by hand only; the one normal form (ConvertTo-TagList). An invalid tag refuses the edit.
        $tc = ConvertTo-TagList -Tags @($Ask.tags | Where-Object { $null -ne $_ })
        if (-not $tc.ok) { return (& $fail $tc.error) }
        if ((@($tc.tags) -join '|') -cne (@(Get-LkProp $Rec 'tags' @()) -join '|')) { $ch.tags = @($tc.tags) }
    }
    if ($Ask.ContainsKey('summary')) {
        $s = ([string]$Ask.summary).Trim()
        if (-not (Test-EditText $s 2000)) { return (& $fail 'The summary can be at most 2,000 characters.') }
        if ($s -cne (Get-LkString $Rec 'summary')) { $ch.summary = $s }
    }
    if ($Ask.ContainsKey('url')) {
        $u = ([string]$Ask.url).Trim()
        $isLink = (Get-LkString $Rec 'type') -like 'link-*' -or (Get-LkString $Rec 'url')
        if (-not $isLink) { return (& $fail 'Only a link page has an address.') }
        if ($u -notmatch '^(?i)https?://[^\s/?#]+' -or $u.Length -gt 2000) { return (& $fail 'The address must be an http(s) link.') }
        if ($u -ne (Get-LkString $Rec 'url')) {
            $b1 = [string](Invoke-Store $Store 'LinkBucket' @{ Url = (Get-LkString $Rec 'url') }); $b2 = [string](Invoke-Store $Store 'LinkBucket' @{ Url = $u })
            if ((Get-LkString $Rec 'url') -and $b1 -ne $b2) {
                $why = Get-MoveRefusal -Rec $Rec -What 'address'
                if ($why) { return (& $fail $why) }
                # The address decides a link page's section and type (FEASIBILITY.md, Links).
                $ch.moveTo = $b2
                $ch.type = $(if ($b2 -eq 'Internal links') { 'link-internal' } else { 'link-web' })
            }
            $other = Invoke-Store $Store 'FindPageByUrl' @{ Url = $u }
            if ($other -and (Get-LkString $other 'id') -ne (Get-LkString $Rec 'id')) { return (& $fail "That address already has its own page: $(Get-LkString $other 'title').") }
            $ch.url = $u
            $ch.host = Get-UrlHostName $u
        }
    }
    if ($Ask.ContainsKey('links')) {
        $self = Get-LkString $Rec 'id'
        $seen = @{}
        $links = New-Object System.Collections.Generic.List[object]
        $err = ''
        foreach ($l in @($Ask.links)) {
            if (-not $l) { continue }
            $t = [string](Get-LkProp $l 'target' '')
            if (-not $t -or $seen.ContainsKey($t)) { continue }
            if ($t -eq $self) { $err = 'A page cannot link to itself.'; break }
            if (-not $Pages.ContainsKey($t)) { $err = "Page $t is not in this vault's index."; break }
            $s = [int](Get-LkProp $l 'strength' 1); if ($s -lt 1) { $s = 1 } elseif ($s -gt 3) { $s = 3 }
            $w = ([string](Get-LkProp $l 'why' '')).Trim()
            if (-not (Test-EditText $w 300) -or $w -match '[\r\n]') { $err = 'A link''s reason must be one line of at most 300 characters.'; break }
            $seen[$t] = $true
            $links.Add(@{ target = $t; strength = $s; why = $w })
        }
        if ($err) { return (& $fail $err) }
        $links = @($links.ToArray())
        if ($links.Count -gt 200) { return (& $fail 'At most 200 links per page.') }
        $key = { param($ls) (@($ls) | ForEach-Object { "$(Get-LkProp $_ 'target' ''):$(Get-LkProp $_ 'strength' 1):$(Get-LkProp $_ 'why' '')" }) -join '|' }
        if ((& $key $links) -ne (& $key @(Get-LkProp $Rec 'links' @()))) { $ch.links = $links }
    }
    if ($Ask.ContainsKey('origin')) {
        # Where the page came from ('' = typed in ObsidiNote); also for pages added before it was
        # recorded (D-015). A link page's place comes from its address instead.
        $oc = Resolve-OriginId $Ask.origin   # the one check, as for Add
        if (-not $oc.ok) { return (& $fail $oc.error) }
        $o = $oc.origin
        $urlAfter = if ($ch.ContainsKey('url')) { [string]$ch.url } else { Get-LkString $Rec 'url' }   # judged on the result of this edit
        if ($urlAfter -and $o) { return (& $fail 'A link page''s source is its address.') }
        if ($o -ne (Get-LkString $Rec 'origin')) { $ch.origin = $o }
    }
    @{ ok = $true; message = ''; changes = $ch }
}

# The page's text in Edit (D-126). Only the text the person typed or pasted: a page whose text
# ObsidiNote builds from stored data (a meeting and its series page, a Journal day, a link's summary)
# would lose the edit at the next import or Update, so it is refused, and so is a text that holds
# what Markdown cannot keep. The one home of these rules, for the form's read and for the save.
$script:TextEditMax = 60000
$script:BuiltTextTypes = @{ 'meeting' = 'a meeting page'; 'log' = 'a Journal page'; 'link-internal' = 'a link page'; 'link-web' = 'a link page' }

function ConvertTo-EditText([string]$Text) { (([string]$Text) -replace "`r`n?", "`n").TrimEnd() }

function Get-TextEditRefusal {
    <# Why the text of page $Rec cannot be changed in the window ('' = it can). $Body: the store's
       BodyText of the page ($null: only the rules that need no read). Pure. #>
    param($Rec, $Body = $null)
    $type = Get-LkString $Rec 'type'
    if ($script:BuiltTextTypes.ContainsKey($type)) { return "ObsidiNote writes the text of $($script:BuiltTextTypes[$type]) itself, so a change here would not stay. Open the page in OneNote to add your own notes." }
    if ($null -eq $Body) { return '' }
    if ([int]$Body.outlines -ne 1) { return 'This page has no single text block that ObsidiNote wrote. Change its text in OneNote.' }
    if ($Body.objects) { return 'The text holds a picture, a drawing or a file, which the text box cannot keep. Change this text in OneNote.' }
    if (([string]$Body.markdown).Length -gt $script:TextEditMax) { return 'The text is longer than 60,000 characters. Change it in OneNote.' }
    ''
}

function Get-PageEditText {
    <# The Edit form's read (GET /api/page/text): @{ status = ok | not-found; id; markdown; editable;
       reason }. The text is the page's own body outline as Markdown; when it cannot be changed here,
       editable is $false with the reason and no text. Read only; a failed read throws. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Store, [Parameter(Mandatory)][string]$Id)
    $pages = Get-IndexPageMap (Invoke-Store $Store 'GetIndex')
    if (-not $pages.ContainsKey($Id)) { return @{ status = 'not-found'; id = $Id; markdown = ''; editable = $false; reason = '' } }
    $rec = $pages[$Id]
    $why = Get-TextEditRefusal -Rec $rec
    $md = ''
    if (-not $why) {
        $body = Invoke-Store $Store 'BodyText' @{ PageId = (Get-LkString $rec 'pageId') }
        $why = Get-TextEditRefusal -Rec $rec -Body $body
        if (-not $why) { $md = ConvertTo-EditText ([string]$body.markdown) }
    }
    @{ status = 'ok'; id = $Id; markdown = $md; editable = (-not $why); reason = $why }
}

function Get-TextEditChange {
    <# Validates the text asked for page $Rec; nothing is written. $Ask: text (Markdown), and textWas
       (the text the form opened with: when the page's text is another one now, it was changed in
       OneNote meanwhile and the save is refused, so no edit made there is lost). Links to pages come
       as [words](obsn:<id>) and get the page's link. No link is put on words (D-125): the links are
       the ones in the text. Returns @{ ok; message; lines ($null = the text is as it was) }. #>
    param($Store, $Rec, $Pages, [hashtable]$Ask)
    $fail = { param($m) @{ ok = $false; message = $m; lines = $null } }
    $text = ConvertTo-EditText ([string]$Ask.text)
    if (-not (Test-EditText $text $script:TextEditMax)) { return (& $fail 'The text can be at most 60,000 characters.') }
    $body = Invoke-Store $Store 'BodyText' @{ PageId = (Get-LkString $Rec 'pageId') }
    $why = Get-TextEditRefusal -Rec $Rec -Body $body
    if ($why) { return (& $fail $why) }
    $now = ConvertTo-EditText ([string]$body.markdown)
    if ($Ask.ContainsKey('textWas') -and (ConvertTo-EditText ([string]$Ask.textWas)) -cne $now) { return (& $fail 'The text of this page was changed in OneNote after you opened Edit. Your text was not saved: copy it, close Edit and open it again.') }
    if ($text -ceq $now) { return @{ ok = $true; message = ''; lines = $null } }
    $st = @{ bad = '' }
    $md = [regex]::Replace($text, '\]\(obsn:([^)\s]*)\)', {
            param($m)
            $t = [string]$m.Groups[1].Value
            $link = if ($Pages.ContainsKey($t)) { Get-LkString $Pages[$t] 'link' } else { '' }
            if (-not $link) { $st.bad = $t; return $m.Value }
            '](' + $link.Replace(' ', '%20').Replace('(', '%28').Replace(')', '%29') + ')'
        })
    if ($st.bad) { return (& $fail "The text links to page '$($st.bad)', which is not in this vault.") }
    # A blank line only parts two paragraphs: it is no line of the page (the read leaves empty lines
    # out too, so a saved text reads back as it was typed).
    $lines = @(ConvertFrom-MarkdownText $md | Where-Object { $_ -and (($_['table']) -or @($_['children']).Count -or (-join @(@($_['parts']) | ForEach-Object { [string]$_['text'] })).Trim()) })
    @{ ok = $true; message = ''; lines = $lines }
}

function Edit-Page {
    <# The person edits one of ObsidiNote's pages in the window: title, type (a type or address of
       another section moves the page there, store MovePage; result field moved = the new section),
       topics, aliases, summary, a link page's address, and its links to other pages. Only ObsidiNote's
       own parts are written: the title, the page's obsn.* Meta and the properties outline (the store's
       UpdatePage); "Your notes" is never touched, and the body outline only when `text` is sent
       (D-126: Get-TextEditChange, with `textWas` the text the form opened with). The "Linked from" list of every page
       whose link changed (or that shows this page's title) is rewritten; the index record is updated,
       which regenerates only the affected Index pages. No Copilot.
       $Changes: any of title, type, topics, aliases, summary, url, links (@(@{ target; strength; why })),
       origin (where a page without an address came from; '' = typed).
       Returns @{ status = edited | unchanged | invalid | refused | not-found | failed; message; id;
       changed (field names); backlinks; warnings; ms }. Never throws. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Store, [AllowEmptyString()][string]$Id = '', [hashtable]$Changes = @{})
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = [ordered]@{ status = 'failed'; message = ''; id = $Id; changed = @(); backlinks = 0; warnings = @(); ms = 0 }
    try {
        $ask = @{}; foreach ($k in $script:EditFields) { if ($Changes.ContainsKey($k)) { $ask[$k] = $Changes[$k] } }
        if (-not $Id) { $r.status = 'invalid'; $r.message = 'Which page?' }
        elseif (-not $ask.Count) { $r.status = 'invalid'; $r.message = 'Nothing to change.' }
        else { $r = Invoke-PageEditWrite -Store $Store -Id $Id -Ask $ask -Result $r }
    } catch {
        $r.status = 'failed'
        $r.message = "The page was not changed: $($_.Exception.Message)"
    }
    $r.ms = [int]$sw.ElapsedMilliseconds
    Write-AppLog info ingest 'Page edit finished' @{ status = $r.status; id = $Id; fields = ($r.changed -join ','); backlinks = $r.backlinks; ms = $r.ms }
    $r
}

function Invoke-PageEditWrite {
    param($Store, [string]$Id, [hashtable]$Ask, $Result)
    $r = $Result
    try { Invoke-Store $Store 'AssertWritable' | Out-Null } catch { $r.status = 'refused'; $r.message = "Nothing was changed: $($_.Exception.Message)"; return $r }
    $idx = Invoke-Store $Store 'GetIndex'
    $pages = Get-IndexPageMap $idx
    if (-not $pages.ContainsKey($Id)) { $r.status = 'not-found'; $r.message = "Page $Id is not in this vault's index."; return $r }
    $rec = $pages[$Id]
    $pageId = Get-LkString $rec 'pageId'
    if (-not $pageId) { throw "page $Id has no OneNote page" }
    # The page's own Meta is the truth for its links (the index mirrors it).
    $pg = Invoke-Store $Store 'ReadPage' @{ PageId = $pageId }
    $metaLinks = @(Get-LkProp (Get-LkProp $pg 'meta' @{}) 'links' @())
    if ($metaLinks.Count) { $rec = @{} + $rec; $rec['links'] = $metaLinks }
    if ($Ask.ContainsKey('tags')) { $rec = @{} + $rec; $rec['tags'] = @(Get-OwnTags -Rec $rec -Page $pg) }
    $plan = Get-EditPlan -Store $Store -Rec $rec -Pages $pages -Ask $Ask
    if (-not $plan.ok) { $r.status = 'invalid'; $r.message = $plan.message; return $r }
    $ch = $plan.changes
    # The page's own text (D-126): its body outline is written whole; "Your notes" and every other
    # outline stay as they are.
    $outlines = @()
    if ($Ask.ContainsKey('text')) {
        $tc = Get-TextEditChange -Store $Store -Rec $rec -Pages $pages -Ask $Ask
        if (-not $tc.ok) { $r.status = 'invalid'; $r.message = $tc.message; return $r }
        if ($null -ne $tc.lines) { $ch.text = $true; $outlines = @(@{ role = 'body'; lines = @($tc.lines) }) }
    }
    $r.changed = @($ch.Keys | Where-Object { @('host', 'moveTo') -notcontains $_ } | Sort-Object)
    if (-not $r.changed.Count) { $r.status = 'unchanged'; $r.message = 'Nothing changed.'; return $r }

    $meta = @{}; foreach ($k in 'type', 'topics', 'aliases', 'summary', 'url', 'host', 'links', 'origin', 'tags') { if ($ch.ContainsKey($k)) { $meta[$k] = $ch[$k] } }
    Invoke-Store $Store 'UpdatePage' @{ PageId = $pageId; Meta = $meta; Outlines = $outlines; Title = $(if ($ch.ContainsKey('title')) { $ch.title } else { $null }) } | Out-Null
    $ix = @{ id = $Id }; foreach ($k in @($meta.Keys)) { $ix[$k] = $meta[$k] }
    if ($ch.ContainsKey('title')) { $ix.title = $ch.title }
    try { Invoke-Store $Store 'IndexUpdatePage' @{ Page = $ix } | Out-Null }
    catch { $r.warnings = @($r.warnings) + "The index was not updated; the next start reads the page again ($($_.Exception.Message))." }
    $moved = ''
    if ($ch.ContainsKey('moveTo')) {
        # A type or address of another section moves the page there (store MovePage: a new hierarchy
        # id and link, found again by its obsn.id; the index record follows, and links to it in the
        # text of the pages that link to it are pointed at its new link).
        try {
            $mv = Invoke-Store $Store 'MovePage' @{ Id = $Id; Bucket = [string]$ch.moveTo; Type = '' }
            $moved = [string](Get-LkProp $mv 'to' '')
            $r.warnings = @($r.warnings) + @(@(Get-LkProp $mv 'warnings' @()) | Where-Object { $_ })
        }
        catch { $r.warnings = @($r.warnings) + "The page was saved but stays in its section: $($_.Exception.Message)" }
    }

    # "Linked from" on the pages this one links to now or did before (when the links or the title changed).
    $old = @(@(Get-LkProp $rec 'links' @()) | ForEach-Object { [string](Get-LkProp $_ 'target' (Get-LkProp $_ 't' '')) })
    $new = if ($ch.ContainsKey('links')) { @($ch.links | ForEach-Object { $_['target'] }) } else { $old }
    $targets = if ($ch.ContainsKey('title') -or $moved) { @($old + $new) } elseif ($ch.ContainsKey('links')) { @(@($old | Where-Object { $new -notcontains $_ }) + @($new | Where-Object { $old -notcontains $_ })) } else { @() }
    if (@($targets | Where-Object { $_ }).Count) {
        $fresh = Invoke-Store $Store 'GetIndex'
        $bl = Update-Backlinks -Store $Store -Index $fresh -Targets @($targets | Where-Object { $_ -and $pages.ContainsKey($_) })
        $r.backlinks = $bl.count
        $r.warnings = @($r.warnings) + @($bl.warnings)
    }
    $r.status = 'edited'
    $r.message = "Saved: $(if ($ch.ContainsKey('title')) { $ch.title } else { Get-LkString $rec 'title' })$(if ($moved) { ", moved to $moved" })"
    $r['moved'] = $moved
    $r
}

# ---------------------------------------------------------------------------- tags (set by hand, 2026-11-15)
# Tags live in the page's own obsn.tags Meta (the truth), its properties outline ("tags: a, b") and
# its index record. Only the person sets them: Add and link Update never read or write the field, and
# the store merges an update into the page's Meta, so a Copilot step keeps them. A page that never
# had a tag has no Meta: no upgrade step is needed (a missing value means no tags).

function Get-OwnTags {
    <# A page's own tags: its obsn.tags Meta when the page was read ($Page from the store's ReadPage;
       the page wins), else the index record's. Returns the list on the pipeline; wrap in @(). #>
    param($Rec, $Page)
    $meta = Get-LkProp $Page 'meta' $null
    $src = if ($meta -is [hashtable] -and $meta.ContainsKey('tags')) { @($meta['tags']) } else { @(Get-LkProp $Rec 'tags' @()) }
    @($src | Where-Object { $_ } | ForEach-Object { [string]$_ })
}

function Write-TagPlan {
    <# Writes a tag plan: @(@{ id; pageId; tags; write (the page's Meta differs); mirror (only the
       index record differs) }). The page first (Meta + properties outline through UpdatePage, never
       the body or "Your notes"), then the index records, in one Index write when the store can.
       Returns @{ changed (pages written); warnings }. #>
    param($Store, [object[]]$Plan = @())
    $changed = 0; $warn = @(); $ix = @()
    foreach ($p in @($Plan)) {
        if (-not $p.write -and -not $p.mirror) { continue }
        if ($p.write) {
            try { Invoke-Store $Store 'UpdatePage' @{ PageId = $p.pageId; Meta = @{ tags = @($p.tags) }; Outlines = @(); Title = $null } | Out-Null; $changed++ }
            catch { $warn += "Page $($p.id) was not changed: $($_.Exception.Message)"; continue }
        }
        $ix += @{ id = $p.id; tags = @($p.tags) }
    }
    if ($ix.Count) {
        try {
            if ((Get-LkProp $Store 'IndexUpdatePages' $null) -is [scriptblock]) { Invoke-Store $Store 'IndexUpdatePages' @{ Pages = $ix } | Out-Null }
            else { foreach ($i in $ix) { Invoke-Store $Store 'IndexUpdatePage' @{ Page = $i } | Out-Null } }
        } catch { $warn += "The index was not updated; the next start reads the pages again ($($_.Exception.Message))." }
    }
    @{ changed = $changed; warnings = $warn }
}

function Set-PageTags {
    <# The person tags pages of the active vault (POST /api/pages/tag): every page in $Ids gets the
       tags in $Add and loses the ones in $Remove. Everything is checked before anything is written:
       an invalid tag, an unknown page or a page that would pass 12 tags writes nothing. No Copilot.
       Returns @{ status = tagged | invalid | refused | not-found | failed; message; changed (pages
       changed); pages = @(@{ id; tags }) for every listed page; warnings; ms }. Never throws. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Store, [string[]]$Ids = @(), [object[]]$Add = @(), [object[]]$Remove = @())
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = [ordered]@{ status = 'failed'; message = ''; changed = 0; pages = @(); warnings = @(); ms = 0 }
    try { $r = Invoke-PageTagWrite -Store $Store -Ids $Ids -Add $Add -Remove $Remove -Result $r }
    catch { $r.status = 'failed'; $r.message = "The tags were not changed: $($_.Exception.Message)" }
    $r.ms = [int]$sw.ElapsedMilliseconds
    Write-AppLog info ingest 'Tagging finished' @{ status = $r.status; pages = @($r.pages).Count; changed = $r.changed; ms = $r.ms }
    $r
}

function Invoke-PageTagWrite {
    param($Store, [string[]]$Ids, [object[]]$Add, [object[]]$Remove, $Result)
    $r = $Result
    $bad = { param($m) $r.status = 'invalid'; $r.message = $m; $r }
    $want = @($Ids | Where-Object { $_ } | Select-Object -Unique)
    if (-not $want.Count) { return (& $bad 'Choose at least one page.') }
    if ($want.Count -gt 200) { return (& $bad 'At most 200 pages at a time.') }
    $a = ConvertTo-TagList -Tags @($Add)
    if (-not $a.ok) { return (& $bad $a.error) }
    $rm = ConvertTo-TagList -Tags @($Remove) -Max ([int]::MaxValue)
    if (-not $rm.ok) { return (& $bad $rm.error) }
    if (-not @($a.tags).Count -and -not @($rm.tags).Count) { return (& $bad 'Nothing to add or remove.') }
    try { Invoke-Store $Store 'AssertWritable' | Out-Null } catch { $r.status = 'refused'; $r.message = "Nothing was changed: $($_.Exception.Message)"; return $r }
    $pages = Get-IndexPageMap (Invoke-Store $Store 'GetIndex')
    foreach ($id in $want) { if (-not $pages.ContainsKey($id)) { $r.status = 'not-found'; $r.message = "Page $id is not in this vault's index."; return $r } }
    $plan = New-Object System.Collections.Generic.List[object]
    foreach ($id in $want) {
        $rec = $pages[$id]
        $pageId = Get-LkString $rec 'pageId'
        if (-not $pageId) { throw "page $id has no OneNote page" }
        $own = @(Get-OwnTags -Rec $rec -Page (Invoke-Store $Store 'ReadPage' @{ PageId = $pageId }))
        $new = @($own | Where-Object { @($rm.tags) -notcontains $_ }) + @($a.tags | Where-Object { $own -notcontains $_ -or @($rm.tags) -contains $_ })
        $n = ConvertTo-TagList -Tags $new
        if (-not $n.ok) { return (& $bad "$($n.error) '$(Get-LkString $rec 'title')' would have more.") }
        $recTags = @(Get-LkProp $rec 'tags' @()) -join '|'
        $plan.Add(@{ id = $id; pageId = $pageId; tags = @($n.tags); write = ((@($n.tags) -join '|') -cne ($own -join '|')); mirror = ((@($n.tags) -join '|') -cne $recTags) })
    }
    $plan = @($plan.ToArray())
    $w = Write-TagPlan -Store $Store -Plan $plan
    $r.changed = $w.changed
    $r.warnings = @($w.warnings)
    $r.pages = @($plan | ForEach-Object { [ordered]@{ id = $_.id; tags = [string[]]@($_.tags) } })
    $r.status = 'tagged'
    $r.message = "Tags changed on $($w.changed) page$(if ($w.changed -ne 1) { 's' })."
    $r
}

function Rename-Tag {
    <# The person renames a tag across the active vault (POST /api/tags/rename): every page that has
       $From gets $To in its place (no duplicate when it already has $To); $To = '' removes the tag
       from every page. Pages are found through the index; each page's own Meta is what is changed.
       Returns @{ status = renamed | invalid | refused | failed; message; changed; warnings; ms }. #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Store, [AllowEmptyString()][string]$From = '', [AllowEmptyString()][string]$To = '')
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = [ordered]@{ status = 'failed'; message = ''; changed = 0; warnings = @(); ms = 0 }
    try {
        $f = ConvertTo-TagList -Tags @($From)
        $t = if ($To.Trim()) { ConvertTo-TagList -Tags @($To) } else { @{ ok = $true; tags = @(); error = '' } }
        if (-not $f.ok) { $r.status = 'invalid'; $r.message = $f.error }
        elseif (-not $t.ok) { $r.status = 'invalid'; $r.message = $t.error }
        else {
            $ok = $true
            try { Invoke-Store $Store 'AssertWritable' | Out-Null } catch { $ok = $false; $r.status = 'refused'; $r.message = "Nothing was changed: $($_.Exception.Message)" }
            if ($ok) {
                $old = [string]$f.tags[0]; $new = if (@($t.tags).Count) { [string]$t.tags[0] } else { '' }
                $plan = @(if ($old -cne $new) {
                    foreach ($rec in @((Get-IndexPageMap (Invoke-Store $Store 'GetIndex')).Values)) {
                        if (@(Get-LkProp $rec 'tags' @()) -cnotcontains $old) { continue }
                        $pageId = Get-LkString $rec 'pageId'
                        if (-not $pageId) { continue }
                        $own = @(Get-OwnTags -Rec $rec -Page (Invoke-Store $Store 'ReadPage' @{ PageId = $pageId }))
                        $next = @(foreach ($x in $own) { if ($x -cne $old) { $x } elseif ($new -and $own -cnotcontains $new) { $new } })
                        @{ id = (Get-LkString $rec 'id'); pageId = $pageId; tags = $next; write = (($next -join '|') -cne ($own -join '|')); mirror = $true }
                    }
                })
                $w = Write-TagPlan -Store $Store -Plan $plan
                $r.changed = $w.changed; $r.warnings = @($w.warnings)
                $r.status = 'renamed'
                $r.message = if ($new) { "Renamed on $($w.changed) page$(if ($w.changed -ne 1) { 's' })." } else { "Removed from $($w.changed) page$(if ($w.changed -ne 1) { 's' })." }
            }
        }
    } catch { $r.status = 'failed'; $r.message = "The tag was not changed: $($_.Exception.Message)" }
    $r.ms = [int]$sw.ElapsedMilliseconds
    Write-AppLog info ingest 'Tag rename finished' @{ status = $r.status; changed = $r.changed; ms = $r.ms }
    $r
}

Export-ModuleMember -Function Update-SeriesPage, Get-SeriesMergePlan, Invoke-SeriesMerge, Join-MeetingData, Get-RetirePlan, Invoke-PageRetire, Set-PageTags, Rename-Tag, Get-IngestStoreContract, Get-MissingStoreFunctions, New-RequestRef, Invoke-AddRequest, Receive-AddAnswer, Get-ChatAnswerFor, Undo-AddRequest, Update-LinkSummary, Add-AnchorLinks, ConvertTo-BodyLines, Get-IncomingSources, Get-InboxTitle, Add-PageLink, Test-PagesLinked, Edit-Page, Get-PageEditText, Test-WeakLinkIt, Update-LinkItStrength
