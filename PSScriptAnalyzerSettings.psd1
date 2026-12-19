@{
    # Write-Host is used on purpose: coloured console output for the operator, the same
    # lines also go to the log file through Write-VmscLog.
    ExcludeRules = @('PSAvoidUsingWriteHost')
}
