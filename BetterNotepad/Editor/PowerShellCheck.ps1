# Runs inside PowerShell for as long as Better Notepad has scripts to check. Each input line is
# "<id> <script as Base64 UTF-8>" (or "<id> commands", for the names of all commands); each output line is JSON with the errors PowerShell's own parser
# found. Scripts are only parsed here, never run.
#
# Left out: types that only exist on Windows or in modules, and workflows, which Windows PowerShell
# 5.1 supports but this newer PowerShell does not.
$skip = 'TypeNotFound','WorkflowNotSupportedInPowerShellCore'
$out = [Console]::OpenStandardOutput()
while ($null -ne ($line = [Console]::In.ReadLine())) {
    $id, $body = $line.Split(' ', 2)
    if ($body -eq 'commands') {
        # Names only: the modules themselves are not loaded.
        $names = @(Get-Command -CommandType Cmdlet, Function | ForEach-Object Name | Where-Object { $_ -match '^[a-z]+-\w+$' })
        $json = ConvertTo-Json @{ id = [int]$id; errors = @(); commands = $names } -Compress -Depth 4
        $bytes = [Text.Encoding]::UTF8.GetBytes($json + "`n")
        $out.Write($bytes, 0, $bytes.Length); $out.Flush()
        continue
    }
    $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($body))
    $tokens = $null; $errors = $null
    $null = [Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
    $list = @(foreach ($e in $errors) { if ($e.ErrorId -notin $skip) {
        @{ s = $e.Extent.StartOffset; e = $e.Extent.EndOffset; m = $e.Message } } })
    $json = ConvertTo-Json @{ id = [int]$id; errors = $list } -Compress -Depth 4
    $bytes = [Text.Encoding]::UTF8.GetBytes($json + "`n")
    $out.Write($bytes, 0, $bytes.Length); $out.Flush()
}
