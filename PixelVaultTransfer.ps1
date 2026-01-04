<#
.SYNOPSIS
    Pixel Infinite Vault - Batch Transfer Script
    
.DESCRIPTION
    Automates the batch transfer of photos from a Google Takeout archive to a 
    Syncthing staging folder for upload via a Pixel XL with unlimited storage.
    
    Features:
    - Moves folders up to 9GB as complete units
    - For folders larger than 9GB, moves individual files in batches
    - Auto-polls staging folder and continues when empty
    - Maintains a migration log for resume capability
    - Skips the Trash folder
    
.NOTES
    Author: Pixel Infinite Vault Pipeline
    Date: 2026-01-03
#>

# ============================================================================
# CONFIGURATION
# ============================================================================

$SourcePath = "E:\FIXER_FINAL\2026-01-01-151414179\Completed\takeout-20251225T141143Z\Takeout\Google Photos"
$StagingPath = "E:\Pixel_Staging"
$LogFile = "E:\migration_log.txt"
$MaxBatchSizeBytes = 15GB
$MaxFileSizeBytes = 1GB  # Skip files larger than this (too big for Pixel)
$PollIntervalSeconds = 30
$DelayAfterEmptySeconds = 30

# Folders to skip
$SkipFolders = @("Trash")

# Log for skipped large files
$SkippedFilesLog = "E:\migration_skipped_large_files.txt"

# ============================================================================
# HELPER FUNCTIONS
# ============================================================================

function Write-Log {
    param(
        [string]$Message,
        [string]$Level = "INFO"
    )
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logMessage = "[$timestamp] [$Level] $Message"
    Write-Host $logMessage -ForegroundColor $(
        switch ($Level) {
            "INFO" { "White" }
            "SUCCESS" { "Green" }
            "WARNING" { "Yellow" }
            "ERROR" { "Red" }
            "BATCH" { "Cyan" }
            default { "White" }
        }
    )
}

function Get-MigratedItems {
    <#
    .SYNOPSIS
        Reads the migration log and returns a set of already-migrated paths
    #>
    $migrated = @{}
    if (Test-Path $LogFile) {
        Get-Content $LogFile | ForEach-Object {
            if ($_ -match "^\[MOVED\] (.+)$") {
                $migrated[$matches[1]] = $true
            }
        }
    }
    return $migrated
}

function Add-MigrationLog {
    param([string]$Path)
    "[MOVED] $Path" | Out-File -FilePath $LogFile -Append -Encoding UTF8
}

function Test-StagingEmpty {
    <#
    .SYNOPSIS
        Checks if the staging folder is empty (only .stfolder allowed)
    #>
    $items = Get-ChildItem -Path $StagingPath -Force | Where-Object { $_.Name -ne ".stfolder" }
    return ($items.Count -eq 0)
}

function Get-FolderSizeBytes {
    param([string]$Path)
    $size = (Get-ChildItem -Path $Path -Recurse -File -ErrorAction SilentlyContinue | 
        Measure-Object -Property Length -Sum).Sum
    return [long]($size -as [long])
}

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return "{0:N2} GB" -f ($Bytes / 1GB) }
    elseif ($Bytes -ge 1MB) { return "{0:N2} MB" -f ($Bytes / 1MB) }
    else { return "{0:N2} KB" -f ($Bytes / 1KB) }
}

function Wait-ForStagingEmpty {
    <#
    .SYNOPSIS
        Polls the staging folder until it's empty, then waits the safety delay
    #>
    Write-Log "Waiting for staging folder to be cleared..." "INFO"
    Write-Log "  (Delete contents of $StagingPath after Pixel uploads and 'Free up space')" "INFO"
    
    while (-not (Test-StagingEmpty)) {
        Write-Host "." -NoNewline
        Start-Sleep -Seconds $PollIntervalSeconds
    }
    Write-Host ""
    
    Write-Log "Staging folder is empty! Waiting $DelayAfterEmptySeconds seconds safety delay..." "SUCCESS"
    Start-Sleep -Seconds $DelayAfterEmptySeconds
}

# ============================================================================
# BATCH BUILDING LOGIC
# ============================================================================

function Get-NextBatch {
    <#
    .SYNOPSIS
        Determines the next batch of items to move (folders or files)
        Returns an array of objects with Path, Size, and Type (Folder/File)
    #>
    param([hashtable]$Migrated)
    
    $batch = @()
    $batchSize = 0
    
    # Get all source folders, excluding skipped ones
    $folders = Get-ChildItem -Path $SourcePath -Directory | 
    Where-Object { $_.Name -notin $SkipFolders } |
    Sort-Object Name
    
    foreach ($folder in $folders) {
        $folderPath = $folder.FullName
        
        # Skip if entire folder already migrated
        if ($Migrated.ContainsKey($folderPath)) {
            continue
        }
        
        $folderSize = Get-FolderSizeBytes -Path $folderPath
        
        # Case 1: Folder fits in 9GB and batch has room
        if ($folderSize -le $MaxBatchSizeBytes) {
            if (($batchSize + $folderSize) -le $MaxBatchSizeBytes) {
                $batch += [PSCustomObject]@{
                    Path = $folderPath
                    Name = $folder.Name
                    Size = $folderSize
                    Type = "Folder"
                }
                $batchSize += $folderSize
                
                # If we've filled the batch reasonably (>7GB), stop looking
                if ($batchSize -ge (7GB)) {
                    break
                }
            }
            elseif ($batch.Count -gt 0) {
                # Current batch is full, stop here
                break
            }
        }
        # Case 2: Folder is larger than 9GB - need to process files individually
        else {
            Write-Log "Large folder detected: $($folder.Name) ($(Format-Size $folderSize))" "WARNING"
            
            # Get all files in this folder (recursively) that haven't been migrated
            # Also filter out files that are too large
            $files = Get-ChildItem -Path $folderPath -Recurse -File | 
            Where-Object { 
                (-not $Migrated.ContainsKey($_.FullName)) -and ($_.Length -le $MaxFileSizeBytes)
            } |
            Sort-Object FullName
            
            # Log any skipped large files
            $largeFiles = Get-ChildItem -Path $folderPath -Recurse -File | 
            Where-Object { $_.Length -gt $MaxFileSizeBytes }
            foreach ($largeFile in $largeFiles) {
                if (-not $Migrated.ContainsKey($largeFile.FullName)) {
                    Write-Log "  SKIPPING large file: $($largeFile.Name) ($(Format-Size $largeFile.Length))" "WARNING"
                    "[SKIPPED-TOO-LARGE] $($largeFile.FullName) | $(Format-Size $largeFile.Length)" | Out-File -FilePath $SkippedFilesLog -Append -Encoding UTF8
                    # Mark as migrated so we don't keep warning about it
                    Add-MigrationLog -Path $largeFile.FullName
                    $Migrated[$largeFile.FullName] = $true
                }
            }
            
            if ($files.Count -eq 0) {
                # All files migrated, mark folder as complete
                Add-MigrationLog -Path $folderPath
                $Migrated[$folderPath] = $true
                continue
            }
            
            foreach ($file in $files) {
                $fileSize = $file.Length
                
                if (($batchSize + $fileSize) -le $MaxBatchSizeBytes) {
                    $batch += [PSCustomObject]@{
                        Path         = $file.FullName
                        Name         = $file.Name
                        Size         = $fileSize
                        Type         = "File"
                        SourceFolder = $folder.Name
                        RelativePath = $file.FullName.Substring($folderPath.Length + 1)
                    }
                    $batchSize += $fileSize
                }
                elseif ($batch.Count -gt 0) {
                    # Batch is full
                    break
                }
                else {
                    # Single file larger than max batch - move it alone
                    Write-Log "Single large file: $($file.Name) ($(Format-Size $fileSize))" "WARNING"
                    $batch += [PSCustomObject]@{
                        Path         = $file.FullName
                        Name         = $file.Name
                        Size         = $fileSize
                        Type         = "File"
                        SourceFolder = $folder.Name
                        RelativePath = $file.FullName.Substring($folderPath.Length + 1)
                    }
                    $batchSize += $fileSize
                    break
                }
            }
            
            # If we got files from a large folder, process just this batch
            if ($batch.Count -gt 0) {
                break
            }
        }
    }
    
    return @{
        Items     = $batch
        TotalSize = $batchSize
    }
}

function Move-Batch {
    <#
    .SYNOPSIS
        Moves the batch items to the staging folder
    #>
    param($BatchData, [hashtable]$Migrated)
    
    $items = $BatchData.Items
    $totalSize = $BatchData.TotalSize
    $movedCount = 0
    
    Write-Log ("=" * 70) "BATCH"
    Write-Log "MOVING BATCH: $($items.Count) item(s), Total Size: $(Format-Size $totalSize)" "BATCH"
    Write-Log ("=" * 70) "BATCH"
    
    foreach ($item in $items) {
        try {
            if ($item.Type -eq "Folder") {
                # Move entire folder
                $destPath = Join-Path $StagingPath $item.Name
                Write-Log "  [FOLDER] $($item.Name) -> $(Format-Size $item.Size)"
                Move-Item -Path $item.Path -Destination $destPath -Force
                Add-MigrationLog -Path $item.Path
                $Migrated[$item.Path] = $true
                $movedCount++
            }
            else {
                # Move individual file, preserving folder structure
                $destFolder = Join-Path $StagingPath $item.SourceFolder
                $destSubPath = Split-Path $item.RelativePath -Parent
                if ($destSubPath) {
                    $destFolder = Join-Path $destFolder $destSubPath
                }
                
                if (-not (Test-Path $destFolder)) {
                    New-Item -Path $destFolder -ItemType Directory -Force | Out-Null
                }
                
                $destPath = Join-Path $destFolder $item.Name
                Write-Log "  [FILE] $($item.SourceFolder)\$($item.RelativePath) -> $(Format-Size $item.Size)"
                Move-Item -Path $item.Path -Destination $destPath -Force
                Add-MigrationLog -Path $item.Path
                $Migrated[$item.Path] = $true
                $movedCount++
            }
        }
        catch {
            Write-Log "  ERROR moving $($item.Path): $_" "ERROR"
        }
    }
    
    Write-Log "Batch complete: $movedCount item(s) moved" "SUCCESS"
    return $movedCount
}

# ============================================================================
# MAIN EXECUTION
# ============================================================================

function Start-Migration {
    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "     PIXEL INFINITE VAULT - BATCH TRANSFER SCRIPT" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host ""
    
    Write-Log "Source: $SourcePath"
    Write-Log "Staging: $StagingPath"
    Write-Log "Max Batch Size: $(Format-Size $MaxBatchSizeBytes)"
    Write-Log "Max File Size: $(Format-Size $MaxFileSizeBytes) (larger files will be skipped)"
    Write-Log "Log File: $LogFile"
    Write-Log "Skipped Files Log: $SkippedFilesLog"
    Write-Host ""
    
    # Validate paths
    if (-not (Test-Path $SourcePath)) {
        Write-Log "Source path does not exist: $SourcePath" "ERROR"
        return
    }
    
    if (-not (Test-Path $StagingPath)) {
        Write-Log "Staging path does not exist: $StagingPath" "ERROR"
        return
    }
    
    # Load migration log
    $migrated = Get-MigratedItems
    Write-Log "Loaded migration log: $($migrated.Count) items already processed"
    
    # Check initial staging state
    if (-not (Test-StagingEmpty)) {
        Write-Log "Staging folder is not empty. Waiting for it to be cleared..." "WARNING"
        Wait-ForStagingEmpty
    }
    
    $batchNumber = 0
    $totalMoved = 0
    
    # Main loop
    while ($true) {
        $batchNumber++
        Write-Host ""
        Write-Log "========== BATCH #$batchNumber ==========" "BATCH"
        
        # Get next batch
        $batchData = Get-NextBatch -Migrated $migrated
        
        if ($batchData.Items.Count -eq 0) {
            Write-Host ""
            Write-Log ("=" * 70) "SUCCESS"
            Write-Log "MIGRATION COMPLETE!" "SUCCESS"
            Write-Log "Total batches processed: $($batchNumber - 1)" "SUCCESS"
            Write-Log "Total items moved: $totalMoved" "SUCCESS"
            Write-Log ("=" * 70) "SUCCESS"
            break
        }
        
        # Move the batch
        $movedCount = Move-Batch -BatchData $batchData -Migrated $migrated
        $totalMoved += $movedCount
        
        # Wait for staging to be cleared before next batch
        Write-Host ""
        Write-Log "Batch #$batchNumber complete. Waiting for Pixel sync cycle..." "INFO"
        Write-Log "  1. Wait for Syncthing to sync to Pixel" "INFO"
        Write-Log "  2. Wait for Google Photos backup to complete" "INFO"
        Write-Log "  3. Run 'Free up space' on Pixel" "INFO"
        Write-Log "  4. Delete contents of $StagingPath (keep .stfolder)" "INFO"
        Write-Host ""
        
        Wait-ForStagingEmpty
    }
}

# Run the migration
Start-Migration
