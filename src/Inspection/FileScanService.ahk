; 批量导入目录扫描工作器服务。
; 扫描只接受用户明确选择的目录，并在独立进程中执行；父进程通过唯一结果文件轮询
; 并验证完整头部。父进程从启动时就持有绑定工作器进程对象的内核句柄，
; 即使创建身份暂不可读，取消、超时和退出也能安全终止正确的子进程并完成清理。

class FileScanService {
    static MaximumResultLimit := 20000
    static MaximumContentMatches := 2
    static FailureLaunchFailed := "LaunchFailed"
    static FailureExitedWithoutResult := "ExitedWithoutResult"
    static FailureTimedOut := "TimedOut"
    static FailureMalformedResult := "MalformedResult"
    static FailureCancelled := "Cancelled"

    __New(callbacks, host := "") {
        this.Callbacks := callbacks
        this.ScriptPath := IsObject(host) && host.HasOwnProp("ScriptPath")
            ? host.ScriptPath : A_ScriptFullPath
        this.ScriptDirectory := IsObject(host)
            && host.HasOwnProp("ScriptDirectory")
            ? host.ScriptDirectory : A_ScriptDir
        this.InterpreterPath := IsObject(host)
            && host.HasOwnProp("InterpreterPath")
            ? host.InterpreterPath : A_AhkPath
        this.Compiled := IsObject(host) && host.HasOwnProp("Compiled")
            ? !!host.Compiled : !!A_IsCompiled
        this.ScriptWindow := IsObject(host) && host.HasOwnProp("ScriptWindow")
            ? host.ScriptWindow : A_ScriptHwnd
        this.TempDirectory := IsObject(host)
            && host.HasOwnProp("TempDirectory")
            ? host.TempDirectory : A_Temp
        this.RelocationExcludedRoots := []
        if IsObject(host) && host.HasOwnProp("CandidateExclusionRoots")
            && Type(host.CandidateExclusionRoots) == "Array" {
            for excludedRoot in host.CandidateExclusionRoots
                this.RelocationExcludedRoots.Push(excludedRoot)
        } else if A_Temp != ""
            this.RelocationExcludedRoots.Push(A_Temp)
        this.Workers := Map()
        this.Workers.CaseSense := "Off"
        this.Stopped := false
        this.LastWorkerKind := ""
        this.LastWorkerFailureReason := ""
        this.LastWorkerFailureDetail := ""
        this.LastWorkerFailureTicks := 0
        this.LastWorkerRetryTicks := 0
        this.LastWorkerSuccessTicks := 0
        this.WorkerFailureCount := 0
        this.WorkerFailuresByReason := Map()
        this.WorkerFailuresByReason.CaseSense := "Off"
        this.WorkerFailureLogTicks := Map()
        this.WorkerFailureLogTicks.CaseSense := "Off"
        this.WorkerFailureLogIntervalMs := 30000
    }

    IsSupported(filePath) {
        if !FileExist(filePath) || DirExist(filePath)
            return false
        SplitPath(filePath, &fileName, , &extension)
        if !RegExMatch(extension,
            "i)^(exe|com|msc|ahk|py|pyw|js|vbs|vbe|wsf|ps1|bat|cmd|rb|pl|php|lua|jar|sh|bash|lnk|url|appref-ms)$")
            return false
        candidatePath := this.CanonicalPath(filePath)
        scriptPath := this.CanonicalPath(this.ScriptPath)
        if ((candidatePath != "" && scriptPath != ""
                && candidatePath == scriptPath)
            || RegExMatch(fileName, "i)^_codex_.*\.ahk$"))
            return false
        return true
    }

    AddScannedFile(filePath, deadlineTicks, maximumResults, seen, results) {
        if (this.Now() >= deadlineTicks || results.Length >= maximumResults)
            return false
        if !this.IsSupported(filePath)
            return true
        canonicalPath := this.CanonicalPath(filePath)
        if canonicalPath == ""
            canonicalPath := StrLower(StrReplace(filePath, "/", "\"))
        if !seen.Has(canonicalPath) {
            seen[canonicalPath] := true
            results.Push(filePath)
        }
        return results.Length < maximumResults
    }

    ScanDirectoryFlat(rootPath, deadlineTicks, maximumResults, seen,
        results) {
        if !DirExist(rootPath)
            return true
        try {
            Loop Files, RTrim(rootPath, "\") "\*.*", "F" {
                if (this.Now() >= deadlineTicks
                    || results.Length >= maximumResults)
                    return false
                if InStr(A_LoopFileAttrib, "H")
                    || InStr(A_LoopFileAttrib, "S")
                    continue
                if !this.AddScannedFile(A_LoopFileFullPath,
                    deadlineTicks, maximumResults, seen, results) {
                    return false
                }
            }
        }
        return true
    }

    ScanDirectoryRecursive(rootPath, deadlineTicks, maximumResults,
        seen, results) {
        if !DirExist(rootPath)
            return true
        try {
            Loop Files, RTrim(rootPath, "\") "\*.*", "FR" {
                if InStr(A_LoopFileAttrib, "H")
                    || InStr(A_LoopFileAttrib, "S")
                    continue
                if !this.AddScannedFile(A_LoopFileFullPath, deadlineTicks,
                    maximumResults, seen, results)
                    return false
            }
        }
        return this.Now() < deadlineTicks
            && results.Length < maximumResults
    }

    WriteWorkerFile(outputPath, rootPath, recursive, maximumResults,
        timeoutSeconds) {
        maximumResults := Max(1, Min(Integer(maximumResults),
            FileScanService.MaximumResultLimit))
        deadlineTicks := this.Now() + Max(1, Integer(timeoutSeconds)) * 1000
        seen := Map()
        seen.CaseSense := "Off"
        results := []
        completed := recursive
            ? this.ScanDirectoryRecursive(rootPath, deadlineTicks,
                maximumResults, seen, results)
            : this.ScanDirectoryFlat(rootPath, deadlineTicks,
                maximumResults, seen, results)
        outputText := Format("{}|{}`r`n",
            completed ? "COMPLETE" : "TRUNCATED", results.Length)
        for filePath in results
            outputText .= IniFieldCodec.Encode(filePath) "`r`n"
        tempPath := outputPath ".writing"
        try {
            if !this.DeletePathWithRetry(tempPath)
                return false
            FileAppend(outputText, tempPath, "UTF-16")
            FileMove(tempPath, outputPath, 1)
            return true
        } catch {
            this.DeletePathWithRetry(tempPath)
            return false
        }
    }

    Start(rootPath, recursive, maximumResults, timeoutSeconds) {
        static workerSequence := 0
        if this.Stopped
            return ""
        previousCritical := A_IsCritical
        Critical("On")
        try {
            workerSequence++
            currentWorkerSequence := workerSequence
        } finally {
            Critical(previousCritical ? previousCritical : "Off")
        }
        timeoutSeconds := Max(1, Integer(timeoutSeconds))
        startedTicks := this.Now()
        outputPath := Format("{}\watchdog-import-{}-{}-{}.tmp",
            this.TempDirectory, this.ScriptWindow, startedTicks,
            currentWorkerSequence)
        workerPrefix := this.Compiled
            ? FileScanService.QuoteArgument(this.ScriptPath)
            : FileScanService.QuoteArgument(this.InterpreterPath) " "
                . FileScanService.QuoteArgument(this.ScriptPath)
        command := Format("{} --file-scan-worker {} {} {} {} {}",
            workerPrefix, FileScanService.QuoteArgument(outputPath),
            FileScanService.QuoteArgument(rootPath), recursive ? 1 : 0,
            maximumResults, timeoutSeconds)
        return this.StartPreparedWorker(command, outputPath, startedTicks,
            timeoutSeconds, "Import")
    }

    StartContentMatch(rootPath, previousPath, expectedSize, expectedHash,
        useEverything := false, timeoutSeconds := 60) {
        static contentWorkerSequence := 0
        if this.Stopped
            return ""
        previousCritical := A_IsCritical
        Critical("On")
        try {
            contentWorkerSequence++
            currentWorkerSequence := contentWorkerSequence
        } finally {
            Critical(previousCritical ? previousCritical : "Off")
        }
        timeoutSeconds := Max(1, Integer(timeoutSeconds))
        startedTicks := this.Now()
        outputPath := Format("{}\watchdog-relocation-{}-{}-{}.tmp",
            this.TempDirectory, this.ScriptWindow, startedTicks,
            currentWorkerSequence)
        workerPrefix := this.Compiled
            ? FileScanService.QuoteArgument(this.ScriptPath)
            : FileScanService.QuoteArgument(this.InterpreterPath) " "
                . FileScanService.QuoteArgument(this.ScriptPath)
        command := Format(
            "{} --content-match-worker {} {} {} {} {} {} {}",
            workerPrefix, FileScanService.QuoteArgument(outputPath),
            FileScanService.QuoteArgument(rootPath),
            FileScanService.QuoteArgument(previousPath), expectedSize,
            expectedHash, useEverything ? 1 : 0, timeoutSeconds)
        return this.StartPreparedWorker(command, outputPath, startedTicks,
            timeoutSeconds, "ContentMatch")
    }

    static QuoteArgument(value) {
        ; 按 CommandLineToArgvW 规则转义反斜杠与双引号，保证 C:\ 等盘符根路径被完整传递。
        text := String(value)
        escaped := RegExReplace(text, '(\\+)"', '$1$1"')
        escaped := RegExReplace(escaped, '(\\+)$', '$1$1')
        return '"' escaped '"'
    }

    StartPreparedWorker(command, outputPath, startedTicks, timeoutSeconds,
        kind) {
        workerPid := 0
        workerHandle := 0
        creationIdentity := ""
        try {
            workerPid := this.LaunchWorker(command)
            if !workerPid
                throw Error("后台扫描进程未返回 PID")
            workerHandle := this.OpenWorkerHandle(workerPid)
            try creationIdentity := this.Callbacks.GetCreationIdentity.Call(
                workerPid)
            if !workerHandle && creationIdentity == ""
                throw Error("无法绑定后台扫描进程身份")
        } catch as scanError {
            if workerHandle {
                try this.TerminateBoundWorker(workerHandle, true)
                this.CloseWorkerHandle(workerHandle)
            } else if workerPid && creationIdentity != "" {
                currentCreation := ""
                try currentCreation := this.Callbacks.GetCreationIdentity.Call(
                    workerPid)
                if currentCreation != "" && currentCreation == creationIdentity {
                    try ProcessClose(workerPid)
                    try ProcessWaitClose(workerPid, 1)
                }
            }
            this.DeleteOutputFiles(outputPath)
            failureDetail := this.DiagnosticText(scanError.Message)
            this.RecordWorkerFailure(kind,
                FileScanService.FailureLaunchFailed, failureDetail, 0,
                this.Text("无法启动后台文件扫描：{1}", failureDetail))
            return ""
        }
        job := {Pid: workerPid, Handle: workerHandle, Path: outputPath,
            CreationIdentity: creationIdentity,
            DeadlineTicks: startedTicks + timeoutSeconds * 1000 + 5000,
            Kind: kind}
        rejectedAfterLaunch := false
        previousCritical := A_IsCritical
        Critical("On")
        try {
            if this.Stopped
                rejectedAfterLaunch := true
            else
                this.Workers[outputPath] := job
        } finally {
            Critical(previousCritical ? previousCritical : "Off")
        }
        if rejectedAfterLaunch {
            this.Stop(job.Pid, job.Path, job.CreationIdentity, job.Handle)
            return ""
        }
        return job
    }

    PollContentMatch(job) {
        if !IsObject(job) || !job.HasOwnProp("Path") {
            failureReason := FileScanService.FailureMalformedResult
            this.RecordWorkerFailure("ContentMatch", failureReason,
                "InvalidJob")
            return {Ready: true, Paths: [], Truncated: false, Failed: true,
                FailureReason: failureReason}
        }
        if FileExist(job.Path) {
            paths := this.ReadResult(job.Path, &truncated, &ready,
                &failureReason)
            ; 正式结果路径只会由工作器原子发布；一旦出现但协议损坏，任务
            ; 已经终止，不能继续以“尚未就绪”轮询一个已被清理的工作器。
            return {Ready: true, Paths: paths, Truncated: truncated,
                Failed: !ready, FailureReason: failureReason}
        }
        workerHandle := job.HasOwnProp("Handle") ? job.Handle : 0
        if workerHandle {
            workerExited := this.GetWorkerHandleStatus(workerHandle) == 0
        } else {
            currentCreation := ""
            try currentCreation := this.Callbacks.GetCreationIdentity.Call(
                job.Pid)
            workerExited := !ProcessExist(job.Pid)
                || (job.CreationIdentity != "" && currentCreation != ""
                    && currentCreation != job.CreationIdentity)
        }
        timedOut := this.Now() >= job.DeadlineTicks
        if timedOut || workerExited {
            failureReason := timedOut ? FileScanService.FailureTimedOut
                : FileScanService.FailureExitedWithoutResult
            this.Stop(job.Pid, job.Path, job.CreationIdentity, job.Handle)
            this.RecordWorkerFailure(job.Kind, failureReason,
                timedOut ? "WorkerDeadlineExceeded"
                    : "WorkerExitedBeforeResult", 0,
                this.Text("后台扫描失败或超时") " [FileScan."
                    . job.Kind "=" failureReason "]")
            return {Ready: true, Paths: [], Truncated: false, Failed: true,
                FailureReason: failureReason}
        }
        return {Ready: false, Paths: [], Truncated: false, Failed: false,
            FailureReason: ""}
    }

    StopContentMatch(job) {
        if !IsObject(job) || !job.HasOwnProp("Path")
            return false
        this.Stop(job.Pid, job.Path, job.CreationIdentity, job.Handle)
        this.RecordWorkerFailure(job.Kind,
            FileScanService.FailureCancelled, "CancelledByCaller")
        return true
    }

    LaunchWorker(command) {
        if this.Callbacks.HasOwnProp("RunWorker")
            return this.Callbacks.RunWorker.Call(command,
                this.ScriptDirectory)
        workerPid := 0
        Run(command, this.ScriptDirectory, "Hide", &workerPid)
        return workerPid
    }

    Stop(workerPid, outputPath, creationIdentity := "", workerHandle := 0) {
        if !workerHandle && outputPath != "" && this.Workers.Has(outputPath)
            workerHandle := this.Workers[outputPath].Handle
        try {
            if workerHandle {
                if this.GetWorkerHandleStatus(workerHandle) != 0
                    this.TerminateBoundWorker(workerHandle, true)
            } else if workerPid && creationIdentity != "" {
                currentCreation := ""
                try currentCreation := this.Callbacks.GetCreationIdentity.Call(
                    workerPid)
                if currentCreation != ""
                    && currentCreation == creationIdentity {
                    try ProcessClose(workerPid)
                    try ProcessWaitClose(workerPid, 1)
                }
            }
        } finally {
            this.CloseWorkerHandle(workerHandle)
            this.Forget(outputPath)
            if outputPath && !this.DeleteOutputFiles(outputPath)
                try this.Callbacks.Log.Call(this.Text(
                    "无法清理后台扫描临时文件：{1}", outputPath))
        }
    }

    ReadResult(outputPath, &truncated := false, &resultReady := false,
        &failureReason := "") {
        truncated := false
        resultReady := false
        failureReason := ""
        job := this.Workers.Has(outputPath) ? this.Workers[outputPath] : ""
        jobKind := IsObject(job) && job.HasOwnProp("Kind")
            ? job.Kind : ""
        paths := []
        readFailed := false
        try {
            try resultText := FileRead(outputPath, "UTF-16")
            catch
                readFailed := true
            if !readFailed
                paths := this.ParseResultText(resultText, &truncated,
                    &resultReady)
        } finally {
            workerHandle := this.Workers.Has(outputPath)
                ? this.Workers[outputPath].Handle : 0
            if workerHandle && this.GetWorkerHandleStatus(workerHandle) != 0
                try this.TerminateBoundWorker(workerHandle, true)
            this.CloseWorkerHandle(workerHandle)
            this.Forget(outputPath)
            if !this.DeleteOutputFiles(outputPath)
                try this.Callbacks.Log.Call(this.Text(
                    "无法清理后台扫描结果文件：{1}", outputPath))
        }
        if jobKind != "" {
            if resultReady
                this.RecordWorkerSuccess(jobKind)
            else {
                failureReason := FileScanService.FailureMalformedResult
                this.RecordWorkerFailure(jobKind, failureReason,
                    "InvalidProtocol", 0,
                    this.Text("后台扫描失败或超时") " [FileScan."
                        . jobKind "=MalformedResult]")
            }
        }
        return paths
    }

    ParseResultText(resultText, &truncated := false,
        &resultReady := false) {
        paths := []
        truncated := false
        resultReady := false
        expectedCount := -1
        Loop Parse, resultText, "`n", "`r" {
            if A_LoopField == ""
                continue
            if expectedCount < 0 {
                headerParts := StrSplit(A_LoopField, "|")
                if (headerParts.Length != 2
                    || (headerParts[1] != "COMPLETE"
                        && headerParts[1] != "TRUNCATED"))
                    return []
                try expectedCount := Integer(headerParts[2])
                catch
                    return []
                if (expectedCount < 0
                    || expectedCount > FileScanService.MaximumResultLimit)
                    return []
                truncated := headerParts[1] == "TRUNCATED"
                continue
            }
            if paths.Length >= expectedCount {
                truncated := false
                return []
            }
            paths.Push(IniFieldCodec.Decode(A_LoopField))
        }
        if expectedCount < 0 || paths.Length != expectedCount {
            truncated := false
            return []
        }
        resultReady := true
        return paths
    }

    Forget(outputPath) {
        if outputPath != "" && this.Workers.Has(outputPath)
            this.Workers.Delete(outputPath)
    }

    DeletePathWithRetry(path, maximumAttempts := 4) {
        if path == "" || !FileExist(path)
            return true
        maximumAttempts := Max(1, Integer(maximumAttempts))
        Loop maximumAttempts {
            try FileDelete(path)
            if !FileExist(path)
                return true
            if A_Index < maximumAttempts
                Sleep(10)
        }
        return !FileExist(path)
    }

    DeleteOutputFiles(outputPath) {
        if outputPath == ""
            return true
        outputDeleted := this.DeletePathWithRetry(outputPath)
        writingDeleted := this.DeletePathWithRetry(outputPath ".writing")
        return outputDeleted && writingDeleted
    }

    WriteContentMatchWorkerFile(outputPath, rootPath, previousPath,
        expectedSize, expectedHash, useEverything, timeoutSeconds) {
        expectedHash := StrUpper(Trim(expectedHash))
        try expectedSize := Integer(expectedSize)
        catch
            return false
        if expectedSize < 0
            || !RegExMatch(expectedHash, "^[0-9A-F]{64}$")
            return false
        deadlineTicks := this.Now() + Max(1, Integer(timeoutSeconds)) * 1000
        seen := Map()
        seen.CaseSense := "Off"
        results := []
        completed := false
        if useEverything {
            indexedResult := this.QueryEverythingCandidates(rootPath,
                previousPath, expectedSize)
            if indexedResult.Available {
                completed := true
                for candidatePath in indexedResult.Paths {
                    if !this.AddContentMatch(candidatePath, previousPath,
                            expectedSize, expectedHash, deadlineTicks, seen,
                            results) {
                        ; 两个匹配已经足以证明歧义；否则中断只能表示截止时间
                        ; 已到，必须发布 TRUNCATED，不能把尚未哈希的索引结果
                        ; 当成已排除并据此迁移唯一候选。
                        completed := results.Length
                            >= FileScanService.MaximumContentMatches
                        break
                    }
                }
            }
        }
        if !completed {
            completed := results.Length
                    >= FileScanService.MaximumContentMatches
                || this.ScanContentMatches(rootPath, previousPath,
                    expectedSize, expectedHash, deadlineTicks, seen, results)
        }
        return this.WriteResultFile(outputPath, results,
            completed ? "COMPLETE" : "TRUNCATED")
    }

    ScanContentMatches(rootPath, previousPath, expectedSize, expectedHash,
        deadlineTicks, seen, results) {
        if !DirExist(rootPath)
            return true
        try {
            Loop Files, RTrim(rootPath, "\") "\*.*", "FR" {
                if this.Now() >= deadlineTicks
                    return false
                if results.Length >= FileScanService.MaximumContentMatches
                    return true
                if !this.ExtensionsCompatible(previousPath,
                        A_LoopFileFullPath)
                    continue
                try candidateSize := FileGetSize(A_LoopFileFullPath)
                catch
                    continue
                if candidateSize != expectedSize
                    continue
                if !this.AddContentMatch(A_LoopFileFullPath, previousPath,
                        expectedSize, expectedHash, deadlineTicks, seen,
                        results)
                    return this.Now() < deadlineTicks
            }
        }
        return this.Now() < deadlineTicks
    }

    AddContentMatch(candidatePath, previousPath, expectedSize, expectedHash,
        deadlineTicks, seen, results) {
        if this.Now() >= deadlineTicks
            return false
        if !FileExist(candidatePath) || DirExist(candidatePath)
            || !this.IsRelocationCandidatePathAllowed(candidatePath)
            || !this.ExtensionsCompatible(previousPath, candidatePath)
            || this.CanonicalPath(candidatePath)
                == this.CanonicalPath(previousPath)
            return true
        canonicalPath := this.CanonicalPath(candidatePath)
        if canonicalPath == "" || seen.Has(canonicalPath)
            return true
        seen[canonicalPath] := true
        try candidateSize := FileGetSize(candidatePath)
        catch
            return true
        if candidateSize != expectedSize
            return true
        try contentHash := this.Callbacks.ComputeContentHash.Call(
            candidatePath)
        catch
            contentHash := ""
        if StrUpper(contentHash) == expectedHash
            results.Push(candidatePath)
        return results.Length < FileScanService.MaximumContentMatches
            && this.Now() < deadlineTicks
    }

    IsRelocationCandidatePathAllowed(candidatePath) {
        canonicalPath := this.CanonicalPath(candidatePath)
        if canonicalPath == ""
            return false
        for excludedRoot in this.RelocationExcludedRoots {
            if this.IsPathWithinRoot(canonicalPath, excludedRoot)
                return false
        }
        ; 编辑器历史、版本库元数据和系统回收目录只保存派生副本，不能
        ; 成为可执行守护目标的自动迁移落点。
        static excludedFragments := [
            "\appdata\roaming\code\user\history\",
            "\appdata\roaming\code - insiders\user\history\",
            "\appdata\roaming\vscodium\user\history\",
            "\appdata\roaming\cursor\user\history\",
            "\appdata\roaming\windsurf\user\history\",
            "\.history\", "\.git\", "\.svn\", "\.hg\",
            "\$recycle.bin\", "\system volume information\",
            "\node_modules\.cache\", "\__pycache__\"
        ]
        pathWithBoundary := RTrim(canonicalPath, "\") "\"
        for fragment in excludedFragments {
            if InStr(pathWithBoundary, fragment)
                return false
        }
        return true
    }

    IsPathWithinRoot(candidatePath, rootPath) {
        candidatePath := this.CanonicalPath(candidatePath)
        rootPath := RTrim(this.CanonicalPath(rootPath), "\")
        if candidatePath == "" || rootPath == ""
            return false
        return InStr(candidatePath, rootPath "\") == 1
    }

    ExtensionsCompatible(previousPath, candidatePath) {
        SplitPath(previousPath, , , &previousExtension)
        SplitPath(candidatePath, , , &candidateExtension)
        previousExtension := StrLower(previousExtension)
        candidateExtension := StrLower(candidateExtension)
        if RegExMatch(previousExtension, "i)^(exe|com)$")
            return RegExMatch(candidateExtension, "i)^(exe|com)$") != 0
        return previousExtension != ""
            && previousExtension == candidateExtension
    }

    WriteResultFile(outputPath, results, status := "COMPLETE") {
        outputText := Format("{}|{}`r`n", status, results.Length)
        for filePath in results
            outputText .= IniFieldCodec.Encode(filePath) "`r`n"
        tempPath := outputPath ".writing"
        try {
            if !this.DeletePathWithRetry(tempPath)
                return false
            FileAppend(outputText, tempPath, "UTF-16")
            FileMove(tempPath, outputPath, 1)
            return true
        } catch {
            this.DeletePathWithRetry(tempPath)
            return false
        }
    }

    QueryEverythingCandidates(rootPath, previousPath, expectedSize) {
        queryResult := {Available: false, Paths: []}
        dllPath := this.ScriptDirectory
            . "\third_party\everything\Everything64.dll"
        if !FileExist(dllPath)
            return queryResult
        moduleHandle := DllCall("kernel32\LoadLibraryExW", "WStr", dllPath,
            "Ptr", 0, "UInt", 0x00000900, "Ptr")
        if !moduleHandle
            return queryResult
        try {
            functions := Map()
            for functionName in ["Everything_SetSearchW",
                "Everything_SetMax", "Everything_QueryW",
                "Everything_GetNumResults", "Everything_GetResultFileNameW",
                "Everything_GetResultPathW"] {
                address := DllCall("kernel32\GetProcAddress", "Ptr",
                    moduleHandle, "AStr", functionName, "Ptr")
                if !address
                    return queryResult
                functions[functionName] := address
            }
            SplitPath(previousPath, , , &extension)
            extension := StrLower(extension)
            extensionQuery := RegExMatch(extension, "i)^(exe|com)$")
                ? "ext:exe;com" : "ext:" extension
            query := "size:" expectedSize " " extensionQuery
            DllCall(functions["Everything_SetSearchW"], "WStr", query)
            DllCall(functions["Everything_SetMax"], "UInt", 0xFFFFFFFF)
            if !DllCall(functions["Everything_QueryW"], "Int", true,
                "Int")
                return queryResult
            queryResult.Available := true
            resultCount := DllCall(
                functions["Everything_GetNumResults"], "UInt")
            Loop resultCount {
                resultIndex := A_Index - 1
                fileNamePointer := DllCall(
                    functions["Everything_GetResultFileNameW"], "UInt",
                    resultIndex, "Ptr")
                pathPointer := DllCall(
                    functions["Everything_GetResultPathW"], "UInt",
                    resultIndex, "Ptr")
                if !fileNamePointer || !pathPointer
                    continue
                fileName := StrGet(fileNamePointer, "UTF-16")
                directory := StrGet(pathPointer, "UTF-16")
                candidatePath := RTrim(directory, "\") "\" fileName
                if this.IsPathWithinRoot(candidatePath, rootPath)
                    queryResult.Paths.Push(candidatePath)
            }
            return queryResult
        } catch {
            return queryResult
        } finally DllCall("kernel32\FreeLibrary", "Ptr", moduleHandle)
    }

    OpenWorkerHandle(pid) {
        if !pid
            return 0
        ; SYNCHRONIZE | PROCESS_TERMINATE。句柄绑定的是本次创建的内核进程对象，
        ; 后续即使数字 PID 被复用，也不会误伤复用该 PID 的其它进程。
        return DllCall("kernel32\OpenProcess", "UInt", 0x00100001,
            "Int", false, "UInt", pid, "Ptr")
    }

    GetWorkerHandleStatus(handle) {
        if !handle
            return -1
        waitResult := DllCall("kernel32\WaitForSingleObject", "Ptr", handle,
            "UInt", 0, "UInt")
        if waitResult == 0
            return 0
        if waitResult == 0x00000102
            return 1
        return -1
    }

    TerminateBoundWorker(handle, waitForExit := true) {
        if !handle
            return false
        if this.GetWorkerHandleStatus(handle) == 0
            return true
        if !DllCall("kernel32\TerminateProcess", "Ptr", handle,
            "UInt", 1, "Int")
            return false
        if waitForExit
            DllCall("kernel32\WaitForSingleObject", "Ptr", handle,
                "UInt", 1000, "UInt")
        return true
    }

    CloseWorkerHandle(handle) {
        if handle
            DllCall("kernel32\CloseHandle", "Ptr", handle)
    }

    RecordWorkerFailure(kind, reason, detail := "", retryTicks := 0,
        logMessage := "") {
        kind := this.DiagnosticValue(kind)
        reason := Trim(String(reason))
        if reason == ""
            return false
        detail := this.DiagnosticValue(detail)
        nowTicks := this.Now()
        logKey := kind "|" reason
        shouldLog := false
        previousCritical := A_IsCritical
        Critical("On")
        try {
            this.LastWorkerKind := kind
            this.LastWorkerFailureReason := reason
            this.LastWorkerFailureDetail := detail
            this.LastWorkerFailureTicks := nowTicks
            this.LastWorkerRetryTicks := retryTicks
            this.WorkerFailureCount++
            this.WorkerFailuresByReason[reason] :=
                this.WorkerFailuresByReason.Has(reason)
                ? this.WorkerFailuresByReason[reason] + 1 : 1
            if logMessage != ""
                && (!this.WorkerFailureLogTicks.Has(logKey)
                    || nowTicks - this.WorkerFailureLogTicks[logKey]
                        >= this.WorkerFailureLogIntervalMs) {
                this.WorkerFailureLogTicks[logKey] := nowTicks
                shouldLog := true
            }
        } finally Critical(previousCritical ? previousCritical : "Off")
        if shouldLog && this.Callbacks.HasOwnProp("Log")
            && IsObject(this.Callbacks.Log) {
            try this.Callbacks.Log.Call(logMessage)
        }
        return true
    }

    RecordWorkerSuccess(kind) {
        kind := this.DiagnosticValue(kind)
        successTicks := this.Now()
        previousCritical := A_IsCritical
        Critical("On")
        try {
            this.LastWorkerKind := kind
            this.LastWorkerSuccessTicks := successTicks
        } finally Critical(previousCritical ? previousCritical : "Off")
    }

    BuildDiagnosticText(prefix := "FileScanWorker") {
        previousCritical := A_IsCritical
        Critical("On")
        try {
            text := prefix ".ActiveCount=" this.Workers.Count "`r`n"
                . prefix ".LastKind=" this.LastWorkerKind "`r`n"
                . prefix ".LastFailureReason="
                    . this.LastWorkerFailureReason "`r`n"
                . prefix ".LastFailureDetail="
                    . this.LastWorkerFailureDetail "`r`n"
                . prefix ".LastFailureTicks="
                    . this.LastWorkerFailureTicks "`r`n"
                . prefix ".LastFailureRetryTicks="
                    . this.LastWorkerRetryTicks "`r`n"
                . prefix ".LastSuccessTicks="
                    . this.LastWorkerSuccessTicks "`r`n"
                . prefix ".FailureCount=" this.WorkerFailureCount "`r`n"
            for reason, count in this.WorkerFailuresByReason
                text .= prefix ".FailureByReason."
                    . RegExReplace(reason, "[^A-Za-z0-9_.-]", "_")
                    . "=" count "`r`n"
            return text
        } finally Critical(previousCritical ? previousCritical : "Off")
    }

    DiagnosticValue(value) {
        value := String(value)
        value := RegExReplace(value, "[\r\n=]+", " ")
        return SubStr(value, 1, 500)
    }

    Shutdown(*) {
        jobs := []
        alreadyStopped := false
        previousCritical := A_IsCritical
        Critical("On")
        try {
            if this.Stopped {
                alreadyStopped := true
            } else {
                this.Stopped := true
                for _, job in this.Workers
                    jobs.Push(job)
                this.Workers.Clear()
            }
        } finally {
            Critical(previousCritical ? previousCritical : "Off")
        }
        if alreadyStopped
            return
        for job in jobs
            this.Stop(job.Pid, job.Path, job.CreationIdentity, job.Handle)
    }

    CanonicalPath(path) {
        return this.Callbacks.CanonicalPath.Call(path)
    }

    Now() {
        return this.Callbacks.Now.Call()
    }

    Text(template, values*) {
        if this.Callbacks.HasOwnProp("Localize")
            && IsObject(this.Callbacks.Localize) {
            return this.Callbacks.Localize.Call(template, values*)
        }
        return values.Length ? Format(template, values*) : template
    }

    DiagnosticText(value) {
        if this.Callbacks.HasOwnProp("LocalizeDiagnostic")
            && IsObject(this.Callbacks.LocalizeDiagnostic) {
            return this.Callbacks.LocalizeDiagnostic.Call(value)
        }
        return this.Text(value)
    }
}
